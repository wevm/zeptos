/**
 * Runs the differential corpus of `tests/differential/cases.json` through the package's public
 * API, as incur's `langs/_differential/run.ts` runs its reference CLIs. Each case is a list of
 * operations, and each operation records what it returned or the name and message of what it
 * threw. The TypeScript package is the reference: `ZEPTOS_DIFFERENTIAL_UPDATE=1` writes
 * `tests/differential/golden.json` from this runner, and the Swift binding
 * (`bindings/swift/Tests/ZeptosTests/Differential.swift`) runs the same cases against that file.
 * Objects are written with sorted keys, so the comparison holds values, not field order.
 * @module
 */
import * as Crypto from 'node:crypto'
import * as Fs from 'node:fs/promises'
import * as Os from 'node:os'
import * as Path from 'node:path'
import * as Sqlite from 'node:sqlite'
import {
  Client,
  Event,
  Plugin,
  Provider,
  type Session,
  Store,
  Transport,
  Tree,
  Voice,
} from 'zeptos/lite'
import { Client as FullClient } from 'zeptos'
import { Login } from 'zeptos/login'
import { mcp, stream, voice as voicePlugin, workspace as workspacePlugin } from 'zeptos/plugins'
import { anthropic, ollama, openai, openaiCompatible } from 'zeptos/providers'
import { http } from 'zeptos/transports'
import { gemini, gptLive } from 'zeptos/voices'
import * as Replay from './Replay.js'
import { tools } from './Tools.js'

const root = new URL('../../../', import.meta.url)

/** A spawn draws a random session id. Compare the same stable fields in both node lists. */
function stableNode(node: Tree.Node) {
  const { sessionId: _, ...stable } = node
  return stable
}

/** One operation of a case. Its `op` names it, and the other fields are its arguments. */
type Op = Readonly<Record<string, unknown>> & { op: string }

/** One case: a fixture `zeptos-mock` replays, when the case sends requests, its operations, and its store. */
export type Case = {
  fixture?: string | undefined
  /** Whether the mock also stands in for a subscription login's OAuth issuer, in script mode. */
  issuer?: boolean | undefined
  /** Whether the mock records each request, which `voiceRequest`, `request`, and `requests` read. */
  record?: boolean | undefined
  /** `script` routes each request by its body, where `replay` takes them in order. */
  mode?: 'script' | undefined
  /** A refusal the mock must log, such as a refresh token that is not the newest. */
  refuses?: string | undefined
  name: string
  ops: readonly Op[]
  store?: 'sqlite' | undefined
}

/** What one operation did. */
type Outcome = { error: { message: string; name: string } } | { ok: unknown }

/** The cases. */
export const cases = JSON.parse(
  await Fs.readFile(new URL('tests/differential/cases.json', root), 'utf8'),
) as readonly Case[]

/** The reference results, by case name, or an empty object before the first update. */
export async function golden(): Promise<Record<string, unknown>> {
  const text = await Fs.readFile(new URL('tests/differential/golden.json', root), 'utf8').catch(
    () => '{}',
  )
  return JSON.parse(text) as Record<string, unknown>
}

/** Writes the reference results. */
export async function write(results: Record<string, unknown>): Promise<void> {
  await Fs.writeFile(
    new URL('tests/differential/golden.json', root),
    `${JSON.stringify(sorted(results), null, 1)}\n`,
  )
}

/** `value` with every object's keys sorted, and `undefined` fields left out. */
export function sorted(value: unknown): unknown {
  if (Array.isArray(value)) return value.map(sorted)
  if (value && typeof value === 'object')
    return Object.fromEntries(
      Object.entries(value)
        .filter((entry) => entry[1] !== undefined)
        .sort((a, b) => (a[0] < b[0] ? -1 : 1))
        .map((entry) => [entry[0], sorted(entry[1])]),
    )
  return value
}

/** A request as the corpus records it. */
function summary(request: Session.Request | undefined) {
  if (!request) return null
  const result = request.result
  return {
    error: result?.error,
    message: result?.ok?.message,
    requestId: request.requestId,
    status: request.status,
    steered: result && 'steered' in result ? result.steered : undefined,
  }
}

/** A voice provider as a case writes it. `{mock}` in its base URL names the mock's origin. */
type VoiceSpec = {
  apiKey?: string
  baseUrl?: string
  id: 'gemini' | 'gpt-live'
  model?: string
}

/** The voice provider `spec` describes, or `undefined`. */
function voiceProvider(spec: VoiceSpec | undefined, origin: string): Voice.Provider | undefined {
  if (!spec) return undefined
  const options = {
    ...(spec.apiKey ? { apiKey: spec.apiKey } : {}),
    ...(spec.baseUrl ? { baseUrl: spec.baseUrl.replace('{mock}', origin) } : {}),
    ...(spec.model ? { model: spec.model } : {}),
  }
  return spec.id === 'gemini' ? gemini(options) : gptLive(options)
}

/** Runs `entry` and returns what each operation did. */
export async function run(entry: Case): Promise<readonly Outcome[]> {
  const record = entry.record
    ? await Fs.mkdtemp(Path.join(Os.tmpdir(), 'zeptos-differential-record-'))
    : undefined
  const server = entry.fixture
    ? await Replay.start({
        fixture: entry.fixture,
        ...(entry.issuer ? { issuer: true, mode: 'script' as const } : {}),
        ...(entry.mode ? { mode: entry.mode } : {}),
        ...(record ? { record } : {}),
      })
    : undefined
  const baseUrl = server?.url ?? 'http://127.0.0.1:1'
  const shared = Store.memory()
  const clients = new Map<string, Client.Client>()
  const sessions = new Map<string, Session.Session>()
  // The store the store operations write: memory, or SQLite in memory.
  const memory =
    entry.store === 'sqlite' ? Store.sqlite(new Sqlite.DatabaseSync(':memory:')) : Store.memory()
  const outcomes: Outcome[] = []
  // The login the login operations act on, saved in a fresh home.
  const home = await Fs.mkdtemp(Path.join(Os.tmpdir(), 'zeptos-differential-login-'))
  let login: Login.Login | undefined
  // Each session's voice, and every event the voices emitted, in order.
  const voices = new Map<string, Voice.Voice>()
  const heard: { event: string; value: unknown }[] = []
  // The request id of each routed event, which `heard` writes as `<id>`.
  const routedIds: string[] = []
  let onHeard = () => {}
  // What the listeners of `on` heard, and the signals of hanging workspace calls and permits.
  const log: string[] = []
  const signals: AbortSignal[] = []
  // The listener ids that threw once already.
  const thrown = new Set<string>()
  // Whether the parked store holds back its next inbox read ('armed'), holds one ('parked'), or
  // reads through ('off'), and what an inbox append calls to release it.
  let park: 'armed' | 'off' | 'parked' = 'off'
  let renewed = () => {}
  // A function, since the awaits below change `park` where the compiler cannot see it.
  const parkState = () => park
  // A store over `shared` that answers a turn of the event loop later, as a database does. While
  // `park` is armed it holds its first inbox read until one of its own inbox appends lands.
  const later = () => new Promise((resolve) => setImmediate(resolve))
  const parked = Store.from({
    async append(scope, expected, rows) {
      await later()
      await shared.append(scope, expected, rows)
      if (scope === 'inbox/s1' && parkState() === 'parked') renewed()
    },
    async read(scope, from, limit) {
      await later()
      const rows = await shared.read(scope, from, limit)
      if (scope !== 'inbox/s1' || park !== 'armed' || rows.length === 0) return rows
      park = 'parked'
      // A renewal that never lands releases the read after 5 s, so the case fails, not hangs.
      await Promise.race([
        new Promise<void>((resolve) => (renewed = resolve)),
        new Promise((resolve) => setTimeout(resolve, 5000)),
      ])
      park = 'off'
      return rows
    },
  })
  // A store over `shared` whose journal appends take 50 ms, as on a remote database. It records
  // the scope of each row that lands, or an inbox row itself, and how many journal appends began.
  const landed: string[] = []
  let journalSent = 0
  const slow = Store.from({
    async append(scope, expected, rows) {
      if (scope.startsWith('journal/')) {
        journalSent += 1
        await new Promise((resolve) => setTimeout(resolve, 50))
      }
      await shared.append(scope, expected, rows)
      landed.push(scope.startsWith('inbox/') ? rows[0]! : scope)
    },
    read: (scope, from, limit) => shared.read(scope, from, limit),
  })
  // Wakes an `untilSignals` operation each time a hanging call or permit records its signal.
  let signalled = () => {}
  // The workspace directories `root: "temp"` made, removed after the case.
  const temporaries: string[] = []
  // The requests `onSend` listeners sent.
  const sent: Promise<Session.Request>[] = []
  // The calls a hanging tool received. Each waits for its signal, so only a cancel ends it.
  let started = 0
  let target = Number.POSITIVE_INFINITY
  let reached = () => {}
  const hang = (_context: unknown, call: { signal: AbortSignal }) => {
    started++
    if (started >= target) reached()
    return new Promise<string>((resolve) =>
      call.signal.addEventListener('abort', () => resolve('stopped')),
    )
  }

  for (const op of entry.ops) {
    const at = (op.client as string | undefined) ?? 'a'
    try {
      outcomes.push({ ok: await perform(op, at, (op.session as string | undefined) ?? at) })
    } catch (error) {
      const fields = error as { message?: unknown; name?: unknown }
      outcomes.push({ error: { message: String(fields.message), name: String(fields.name) } })
    }
  }
  for (const session of sessions.values()) await session.dispose()
  await server?.close()
  await Fs.rm(home, { force: true, recursive: true })
  for (const dir of temporaries) await Fs.rm(dir, { force: true, recursive: true })
  if (record) await Fs.rm(record, { force: true, recursive: true })
  if (entry.refuses) {
    const logged = await Replay.verify().then(
      () => '',
      (error: Error) => error.message,
    )
    if (!logged.includes(entry.refuses))
      throw new Error(`zeptos-mock did not refuse: ${entry.refuses}`)
  }
  return outcomes

  async function perform(op: Op, at: string, key: string): Promise<unknown> {
    const session = () => {
      const opened = sessions.get(key)
      if (!opened) throw new Error(`no session ${key}`)
      return opened
    }
    switch (op.op) {
      case 'client': {
        const specs = (op.plugins ?? []) as readonly Spec[]
        const providers = (op.provider ? made(op.provider as ProviderSpec) : undefined) ??
          (op.providers as readonly never[] | undefined) ?? [
            anthropic({ apiKey: 'test-key', baseUrl }),
            ...(op.openai ? [openai({ apiKey: 'sk-test', baseUrl: `${baseUrl}/v1` })] : []),
          ]
        const voice = op.voice as { instructions?: string; provider?: VoiceSpec } | undefined
        const servers = (op.mcp as { servers: Parameters<typeof mcp>[0]['servers'] } | undefined)
          ?.servers
        const create = op.defaults === undefined ? Client.create : FullClient.create
        const client = create({
          ...(op.compaction
            ? { compaction: op.compaction as Client.create.Options['compaction'] }
            : {}),
          ...(op.deadlines
            ? { deadlines: op.deadlines as Client.create.Options['deadlines'] }
            : {}),
          ...(op.defaults === 'none' ? { defaults: [] } : {}),
          ...(op.permissionMode ? { permissionMode: op.permissionMode as 'ask' } : {}),
          ...(op.permit === 'record'
            ? {
                permit: (call: { name: string }) => {
                  log.push(`permit ${call.name}`)
                },
              }
            : {}),
          ...(op.permit === 'hang'
            ? {
                permit: (call: { signal: AbortSignal }) => {
                  signals.push(call.signal)
                  signalled()
                  return new Promise<never>(() => {})
                },
              }
            : {}),
          plugins: [
            ...specs.map(plugin),
            ...(op.root === 'temp' ? [workspacePlugin({ root: await temporary() })] : []),
            ...(servers ? [mcp({ servers })] : []),
            ...(op.stream ? [stream(op.stream as Parameters<typeof stream>[0])] : []),
            ...(op.weather ? [weather(op.weather as Weather)] : []),
            ...(voice
              ? [
                  voicePlugin({
                    ...(voice.instructions ? { instructions: voice.instructions } : {}),
                    provider: voiceProvider(voice.provider, baseUrl) as Voice.Provider,
                  }),
                ]
              : []),
          ],
          ...(op.parallelTools ? { parallelTools: true } : {}),
          providers,
          ...(op.store === 'shared' ? { store: shared } : {}),
          ...(op.store === 'parked' ? { store: parked } : {}),
          ...(op.store === 'slow' ? { store: slow } : {}),
        })
        clients.set((op.as as string | undefined) ?? 'a', client)
        return 'ok'
      }
      case 'session': {
        const client = clients.get(at)!
        const { deadlineMs, ...options } = (op.options ?? {}) as Session.create.Options & {
          deadlineMs?: number
        }
        const opened = await client.session.create({
          ...options,
          ...(deadlineMs === undefined ? {} : { deadline: Date.now() + deadlineMs }),
        })
        sessions.set((op.as as string | undefined) ?? at, opened)
        return 'ok'
      }
      case 'on': {
        const id = op.id as string
        const types = op.types as readonly string[] | undefined
        const events = (events: readonly Event.Event[], live: boolean) => {
          for (const event of events)
            if (!types || types.includes(event.type)) log.push(`${id} ${heardEvent(event, live)}`)
          if (op.throws && events.some((event) => !types || types.includes(event.type))) {
            // Throws on the first batch it hears, then listens quietly.
            if (!thrown.has(id)) {
              thrown.add(id)
              throw new Error(op.throws as string)
            }
          }
        }
        const listeners: Record<string, (value: never) => void> = {
          error: (value: Session.EventMap['error']) =>
            log.push(`${id} error ${value.event}: ${(value.error as Error).message}`),
          events: (value: readonly Event.Event[]) => events(value, false),
          live: (value: readonly Event.Event[]) => events(value, true),
          request: (value: Session.Request) => log.push(`${id} ${value.requestId} ${value.status}`),
          status: (value: Session.Status) => log.push(`${id} status ${value}`),
        }
        const listener = listeners[op.event as string]!
        if (op.once) session().once(op.event as 'request', listener as never)
        else session().on(op.event as 'request', listener as never)
        return 'ok'
      }
      case 'log':
        // `last` reads only the newest entry, as a test that reads `messages.at(-1)` does.
        return op.last ? log.slice(-1) : [...log]
      case 'onMessages':
        // Each request that ended with a message, as the tree tests read the root's answers.
        session().on('request', (request) => {
          if (request.result?.ok) log.push(`${op.id as string} ${request.result.ok.message}`)
        })
        return 'ok'
      case 'settle':
        await session().settle()
        return null
      case 'tree':
        return session().tree().nodes.map(stableNode)
      case 'relation':
        return (
          Tree.relation(session().tree(), { from: op.from as number, to: op.to as number }) ?? null
        )
      case 'relatives':
        return Tree.relatives(session().tree(), {
          down: op.down as number,
          of: op.of as number,
          up: op.up as number,
        })
      case 'childList':
        return session()
          .child.list(op.depth === undefined ? {} : { depth: op.depth as number })
          .map(stableNode)
      case 'childClose':
        session().child.close({ id: op.id as number })
        return null
      case 'childSend':
        await session().child.send({ id: op.id as number, prompt: op.prompt as string })
        return null
      case 'onSend': {
        // Sends from an `events` listener once the request it names ended.
        const opened = session()
        opened.on('events', (events) => {
          for (const event of events)
            if (event.type === 'run.completed' && event.requestId === op.after)
              sent.push(
                opened.send({ prompt: op.prompt as string, requestId: op.requestId as string }),
              )
        })
        return 'ok'
      }
      case 'sent':
        return summary(await session().wait(await sent[0]!))
      case 'untilTool': {
        for await (const event of session().events({ requestId: op.requestId as string }))
          if (event.type === 'tool.call') return event.payload.tool
        return null
      }
      case 'closed': {
        const opened = session()
        if (opened.status !== 'closed')
          await new Promise<void>((resolve) =>
            opened.on('status', (status) => status === 'closed' && resolve()),
          )
        return opened.status
      }
      case 'request': {
        const sent = await Replay.request(record!, op.index as number)
        const picked = pick(sent.body, (op.pick ?? []) as readonly (number | string)[])
        const each = op.each as readonly (number | string)[] | undefined
        if (each && Array.isArray(picked)) return picked.map((item: unknown) => pick(item, each))
        if (op.find !== undefined && Array.isArray(picked))
          return (
            (picked as readonly Record<string, unknown>[]).find((item) => item.type === op.find)
              ?.content ?? null
          )
        if (op.contains !== undefined) return String(picked).includes(op.contains as string)
        return picked
      }
      case 'requests':
        return (await Fs.readdir(record!)).filter((name) => /^req-\d+\.json$/.test(name)).length
      case 'signals':
        return signals.map((signal) => signal.aborted)
      case 'untilSignals':
        // Until that many hanging calls arrived, such as a cell's nested call.
        while (signals.length < (op.count as number))
          await new Promise<void>((resolve) => (signalled = resolve))
        return signals.length
      case 'status':
        return session().status
      case 'same':
        return session() === sessions.get(op.other as string)
      case 'waitClosing': {
        const waiting = session()
          .wait({ requestId: op.requestId as string })
          .then(summary, (error: Error) => ({
            error: { message: error.message, name: error.name },
          }))
        await session().dispose()
        return await waiting
      }
      case 'eventsClosing': {
        // Disposes the session once the loop reads its first event.
        let seen = 0
        try {
          for await (const _ of session().events({ requestId: op.requestId as string })) {
            seen++
            if (seen === 1) await session().dispose()
          }
          return { seen: seen > 0 }
        } catch (error) {
          const fields = error as Error
          return { error: { message: fields.message, name: fields.name }, seen: seen > 0 }
        }
      }
      case 'held': {
        // The second session's call waits for the hold the first one's 429 set.
        const first = session()
        const second = sessions.get(op.other as string)!
        const throttled = Promise.withResolvers<number>()
        first.on('events', (events) => {
          if (events.some((event) => event.type === 'model.attempt.retrying'))
            throttled.resolve(performance.now())
        })
        const request = await first.send({ prompt: op.prompt as string })
        const throttledAt = await throttled.promise
        const other = await second.wait(await second.send({ prompt: op.prompt as string }))
        const held = performance.now() - throttledAt >= (op.ms as number)
        const finished = await first.wait(request)
        return { first: finished.status, held, second: other.status }
      }
      case 'send':
        return summary(
          await session().send({
            prompt: op.prompt as string,
            requestId: op.requestId as string,
            ...(op.steer === undefined ? {} : { steer: op.steer as boolean }),
          }),
        )
      case 'wait':
        return summary(await session().wait({ requestId: op.requestId as string }))
      case 'get':
        return summary(await session().get({ requestId: op.requestId as string }))
      case 'events': {
        const seen: string[] = []
        for await (const event of session().events({
          requestId: op.requestId as string,
          ...(op.after === undefined ? {} : { after: op.after as number }),
        }))
          seen.push(`${event.seq}:${event.type}`)
        return seen
      }
      case 'cancel':
        if (op.requestId !== undefined)
          return summary(await session().cancel({ requestId: op.requestId as string }))
        return (await session().cancel()).map(summary)
      case 'replace':
        return session().replace({
          editId: op.editId as string,
          prompt: op.prompt as string,
          requestId: op.requestId as string,
        })
      case 'move':
        return session().move({
          ...(op.before === undefined ? {} : { before: op.before as string }),
          requestId: op.requestId as string,
        })
      case 'steer':
        return session().steer({ requestId: op.requestId as string })
      case 'compact':
        return session().compact()
      case 'settings':
        await session().settings(op.model === undefined ? {} : { model: op.model as string })
        return null
      case 'yield':
        await session().yield()
        return null
      case 'dispose':
        await session().dispose()
        return null
      case 'disposeLanded': {
        // Disposes once a journal append is in flight, and reports whether the lease's release
        // landed last, after every journal row.
        const until = Date.now() + 2000
        while (journalSent === 0 && Date.now() < until)
          await new Promise((resolve) => setTimeout(resolve, 5))
        await session().dispose()
        const ended = Date.now()
        const release = landed.findIndex(
          (row) =>
            row.startsWith('{"lease"') && (JSON.parse(row) as { until: number }).until <= ended,
        )
        return {
          journalBeforeRelease: landed.lastIndexOf(`journal/${session().id}`) < release,
          releaseLast: release === landed.length - 1,
        }
      }
      case 'recorded': {
        // A recorded request's path and headers, without the transport's own, and its body when
        // `body` is set, with the session, the device id derived from it, and `cch` named.
        const entry = JSON.parse(
          await Fs.readFile(Path.join(record!, `req-${op.index as number}.json`), 'utf8'),
        ) as { body: string; headers: Record<string, string>; path: string }
        const ids = [session().id, entry.headers['x-claude-code-session-id']].filter(
          (id): id is string => id !== undefined,
        )
        const named = (text: string) =>
          ids.reduce((value, id) => value.replaceAll(id, '<session>'), text)
        const headers = Object.fromEntries(
          Object.entries(entry.headers)
            .filter((header) => !transportHeaders.includes(header[0]))
            .filter((header) => !header[0].startsWith('x-stainless-'))
            .map((header) => [header[0], named(header[1])]),
        )
        if (!op.body) return { headers, path: entry.path }
        const device = (id: string) =>
          Crypto.createHash('sha256').update(`omp-claude-device-id-v1:${id}`).digest('hex')
        const body = ids
          .reduce((text, id) => text.replaceAll(device(id), '<device>'), named(entry.body))
          .replace(/cch=[0-9a-f]{5};/, 'cch=<cch>;')
          .replace(/\d{4}-\d{2}-\d{2}/g, '<date>')
          .replace(/Platform: \w+/g, 'Platform: <platform>')
          .replace(/Shell: \w+/g, 'Shell: <shell>')
          .replace(/<shell>[^<]*<\/shell>/g, '<shell><shell></shell>')
          .replace(/<timezone>[^<]*<\/timezone>/g, '<timezone><timezone></timezone>')
        return { body, headers, path: entry.path }
      }
      case 'listenerCount':
        return session().listenerCount(op.event as 'events')
      case 'eventsBreak': {
        // Breaks out of the loop at the first event of type `at`.
        const counts = () =>
          (['events', 'request', 'status'] as const).map((event) => session().listenerCount(event))
        const before = counts()
        for await (const event of session().events({ requestId: op.requestId as string }))
          if (event.type === op.at) break
        // Swift's stream lets its listeners go a hop after the loop ends, so the counts get 1 s.
        const until = Date.now() + 1000
        while (JSON.stringify(counts()) !== JSON.stringify(before) && Date.now() < until)
          await new Promise((resolve) => setTimeout(resolve, 1))
        return { after: counts(), before }
      }
      case 'takeover': {
        // Another process writes its lease row at the end of the shared store's scope.
        const row = JSON.stringify({ lease: 'other', open: [], until: Date.now() + 60_000 })
        for (;;) {
          const length = (await shared.read(op.scope as string, 0, 1000)).length
          try {
            await shared.append(op.scope as string, length, [row])
            return null
          } catch (error) {
            if (!(error instanceof Store.ConflictError)) throw error
          }
        }
      }
      case 'onChild':
        // Each event of child `child` whose type `types` names, with an assistant message's text.
        session().on('child', (child) => {
          if (child.id !== op.child) return
          for (const event of child.events)
            if ((op.types as readonly string[]).includes(event.type))
              log.push(
                `${op.id as string} C${child.id} ${event.type}` +
                  (event.type === 'assistant.message' ? ` ${event.payload.text}` : ''),
              )
        })
        return 'ok'
      case 'waitRouted':
        // The routed request's id is random, so it reads as `<id>`.
        return {
          ...summary(await session().wait({ requestId: routedIds[op.index as number]! })),
          requestId: '<id>',
        }
      case 'bodyWith': {
        // For the last recorded body that holds `includes`, whether it holds each of `contains`.
        const names = (await Fs.readdir(record!)).filter((name) => /^req-\d+\.json$/.test(name))
        names.sort((a, b) => Number(a.slice(4, -5)) - Number(b.slice(4, -5)))
        const bodies = await Promise.all(
          names.map(
            async (name) =>
              (JSON.parse(await Fs.readFile(Path.join(record!, name), 'utf8')) as { body: string })
                .body,
          ),
        )
        const body = bodies.filter((text) => text.includes(op.includes as string)).at(-1)
        if (body === undefined) return null
        return (op.contains as readonly string[]).map((text) => body.includes(text))
      }
      case 'sessions':
        return [...clients.get(at)!.sessions.keys()].sort()
      case 'storeAppend':
        await memory.append(op.scope as string, op.expected as number, op.rows as string[])
        return null
      case 'storeRead':
        return memory.read(op.scope as string, op.from as number, op.limit as number)
      case 'sharedRows': {
        // Waits, within 5 s, for the shared store's scope to hold `min` rows.
        const min = op.min as number
        const until = Date.now() + 5000
        while ((await shared.read(op.scope as string, 0, 1000)).length < min) {
          if (Date.now() > until) return false
          await new Promise((resolve) => setTimeout(resolve, 20))
        }
        return true
      }
      case 'parkedPoll': {
        // Sends from `sender` while the session's next inbox read is held, then runs the
        // session's own turns until a journal append renews the lease and releases the read.
        park = 'armed'
        const sender = clients.get((op.sender as string | undefined) ?? 'b')!
        const answer = sender.inbox
          .send({ prompt: 'ping', requestId: op.requestId as string, sessionId: 's1' })
          .catch(() => 'threw')
        const until = Date.now() + 5000
        while (parkState() !== 'parked') {
          if (Date.now() > until) return 'never parked'
          await new Promise((resolve) => setTimeout(resolve, 10))
        }
        for (let turn = 0; parkState() === 'parked' && turn < 1000; turn++) {
          await session().send({ prompt: 'ping', requestId: `own${turn}` })
          await session().wait({ requestId: `own${turn}` })
        }
        const stillParked = parkState() === 'parked'
        // Releases a read the turns did not, so the answer and the session's dispose end.
        renewed()
        return { answer: await answer, parked: stillParked }
      }
      case 'inbox':
        return clients.get(at)!.inbox.send({
          ...(op.agent === undefined ? {} : { agent: op.agent as number }),
          prompt: op.prompt as string,
          requestId: op.requestId as string,
          sessionId: op.sessionId as string,
        })
      case 'provider':
        return describe(provider(op))
      case 'planBody': {
        let sent: Uint8Array = new Uint8Array()
        const planned = openai({
          plan: () => ({ accessToken: 't', accountId: 'a' }),
          transport: Transport.from({
            request: async (request) => {
              sent = request.body
              return new Response(null, { status: 204 })
            },
            type: 'http',
          }),
        })
        await planned.transport.request({
          body: new TextEncoder().encode(op.body as string),
          headers: new Headers(),
          method: 'POST',
          session: 's',
          signal: new AbortController().signal,
          url: planned.baseUrl,
        })
        return Array.from(sent, (byte) => byte.toString(16).padStart(2, '0')).join('')
      }
      case 'toolsStarted':
        // Resolves once the hanging tool received the count, which the test's timeout bounds.
        await new Promise<void>((resolve) => {
          target = op.count as number
          reached = resolve
          if (started >= target) resolve()
        })
        return started
      case 'toolCount':
        return started
      case 'fromWire':
        return Event.fromWire(op.wire as Event.Wire)
      case 'loginCreate':
        login = Login.create({
          authorizeUrl: `${baseUrl}/oauth/authorize`,
          home,
          issuer: op.issuer as Login.Issuer,
          tokenUrl: (op.tokenUrl as string | undefined) ?? `${baseUrl}/v1/oauth/token`,
        })
        return 'ok'
      case 'loginWrite':
        await Fs.writeFile(Path.join(home, `${login!.issuer}.json`), op.text as string)
        return null
      case 'loginFile': {
        // The deadline depends on the clock, so it reads as 0.
        const file = Path.join(home, `${login!.issuer}.json`)
        const text = await Fs.readFile(file, 'utf8')
        const mode = (await Fs.stat(file)).mode & 0o777
        // Whether the deadline lies about an hour ahead, as a fresh sign-in sets it.
        const expires = Number(/"expires_at_ms":(\d+)/.exec(text)?.[1] ?? 0)
        return {
          expiresInHour: expires - Date.now() > 3_590_000,
          mode,
          text: text.replace(/"expires_at_ms":\d+/, '"expires_at_ms":0'),
        }
      }
      case 'loginRead': {
        const saved = await login!.read()
        return saved ? { accessToken: saved.accessToken, accountId: saved.accountId ?? null } : null
      }
      case 'loginPlan':
        return login!.plan()
      case 'loginSignOut':
        return login!.signOut()
      case 'loginSignIn': {
        // Follows the authorization URL to the issuer's 302, whose location carries the code.
        const follow = async (url: string) =>
          (await fetch(url, { redirect: 'manual' })).headers.get('location') ?? ''
        let pasted = op.via === 'bad-code' ? 'x#y' : ''
        let authorization = ''
        let page = ''
        await login!.signIn({
          ...(op.via === 'code' || op.via === 'bad-code' ? { code: () => pasted } : {}),
          async open(url) {
            authorization = url
            if (op.via === 'bad-code') return
            const redirect = await follow(url)
            if (op.via === 'code') {
              const query = new URL(redirect).searchParams
              pasted = `${query.get('code')}#${query.get('state')}`
            } else
              page = await (
                await fetch(
                  op.via === 'forged' ? redirect.replace(/state=[^&]*/, 'state=forged') : redirect,
                )
              ).text()
          },
        })
        return op.report ? { page, url: unrandom(authorization).replace(baseUrl, '{mock}') } : null
      }
      case 'loginPlanMany': {
        // That many logins on one home plan at once.
        const many = Array.from({ length: op.count as number }, () =>
          Login.create({
            home,
            issuer: login!.issuer,
            tokenUrl: (op.tokenUrl as string | undefined) ?? `${baseUrl}/v1/oauth/token`,
          }),
        )
        return Promise.all(many.map((each) => each.plan()))
      }
      case 'loginTokens': {
        // The token requests the issuer received, in order: each one's body.
        const names = (await Fs.readdir(record!)).filter((name) => /^req-\d+\.json$/.test(name))
        names.sort((a, b) => Number(a.slice(4, -5)) - Number(b.slice(4, -5)))
        const bodies = await Promise.all(
          names.map(
            async (name) =>
              (JSON.parse(await Fs.readFile(Path.join(record!, name), 'utf8')) as { body: string })
                .body,
          ),
        )
        return bodies.filter((body) => /grant_type|"token"/.test(body)).map(unrandom)
      }
      case 'loginPing': {
        const codex = op.provider === 'openai'
        const client = Client.create({
          providers: [
            codex
              ? openai({ baseUrl: `${baseUrl}/backend-api/codex`, plan: login!.plan as never })
              : anthropic({ baseUrl, plan: login!.plan as () => Promise<string> }),
          ],
        })
        const session = await client.session.create(
          codex ? { harness: 'codex', model: 'gpt-6.1-sol' } : { orchestration: 'direct' },
        )
        const finished = await session.wait(await session.send({ prompt: 'ping' }))
        await client.dispose()
        return finished.result?.ok?.message ?? null
      }
      case 'voiceCreate': {
        const options = (op.options ?? {}) as {
          instructions?: string
          provider?: VoiceSpec
          voice?: string
        }
        const actions = (session() as unknown as Record<string, unknown>).voice as {
          create(options: Voice.create.Options): Promise<Voice.Voice>
        }
        const voice = await actions.create({
          ...(options.instructions ? { instructions: options.instructions } : {}),
          ...(options.provider ? { provider: voiceProvider(options.provider, baseUrl) } : {}),
          ...(options.voice ? { voice: options.voice } : {}),
        })
        for (const event of [
          'delegated',
          'ended',
          'liveError',
          'routed',
          'send',
          'settled',
          'unexpected',
        ] as const)
          voice.on(event, (value: unknown) => {
            const fields = value as { requestId?: string }
            if (event === 'routed' && fields.requestId) routedIds.push(fields.requestId)
            // A routed request's id is random, so it reads as `<id>`.
            const fixed =
              event === 'routed' && fields.requestId ? { ...fields, requestId: '<id>' } : value
            heard.push({ event, value: fixed })
            onHeard()
          })
        voices.set(at, voice)
        return 'ok'
      }
      case 'voiceConfig':
        return voices.get(at)!.config
      case 'voiceProvider': {
        const provider = voices.get(at)!.provider
        return { id: provider.id, model: provider.model, provider: provider.provider?.id }
      }
      case 'voiceReceive':
        voices.get(at)!.receive(op.event as string)
        return null
      case 'voiceDisconnected':
        voices.get(at)!.disconnected({ reason: op.reason as string })
        return null
      case 'voiceClose': {
        const closed = voices.get(at)!.close()
        if (op.then !== undefined) voices.get(at)!.receive(op.then as string)
        return await closed
      }
      case 'voiceWait':
        return await voices.get(at)!.wait({ id: op.id as string })
      case 'voiceStatus':
        return voices.get(at)!.status
      case 'voiceUntil': {
        // Resolves once the voices emitted `count` of `event`, which the test's timeout bounds.
        const count = () => heard.filter((entry) => entry.event === op.event).length
        await new Promise<void>((resolve) => {
          onHeard = () => {
            if (count() >= (op.count as number)) resolve()
          }
          onHeard()
        })
        onHeard = () => {}
        return count()
      }
      case 'voiceLog':
        return [...heard]
      case 'voiceConnect': {
        const connected = await voices
          .get(at)!
          .connect((op.sdp === undefined ? undefined : { sdp: op.sdp as string }) as never)
        const host = new URL(baseUrl).host
        return JSON.parse(JSON.stringify(connected).replaceAll(host, '<host>')) as unknown
      }
      case 'voiceRequest': {
        const sent = await Replay.request(record!, op.index as number)
        return {
          authorization: sent.headers.authorization,
          body: sent.body,
          'x-goog-api-key': sent.headers['x-goog-api-key'],
        }
      }
      default:
        throw new Error(`unknown op ${op.op}`)
    }
  }

  /**
   * The providers a `provider` spec describes, with a key from a function when it names `apiKey`,
   * and a transport over `http()` that logs each request's URL and `header` when it names one.
   */
  function made(spec: ProviderSpec): readonly Provider.Provider[] {
    const inner = http()
    const transport =
      spec.header === undefined
        ? undefined
        : Transport.from({
            request: (request) => {
              const value = new Headers(request.headers).get(spec.header!)
              log.push(`sent ${request.url.replace(baseUrl, '{mock}')} ${value}`)
              return inner.request(request)
            },
            type: 'http',
          })
    const key = spec.apiKey
    const apiKey = key === undefined ? {} : { apiKey: async () => key }
    const via = transport ? { transport } : {}
    if (spec.id === 'gateway')
      return [
        ollama(),
        Provider.from({
          baseUrl: `${baseUrl}/v1`,
          headers: () => ({ authorization: 'Bearer gateway-token' }),
          id: 'gateway',
          transport: transport ?? inner,
        }),
      ]
    if (spec.id === 'openaiCompatible')
      return [openaiCompatible({ ...apiKey, baseUrl: `${baseUrl}/v1`, id: 'local', ...via })]
    if (spec.id === 'openai')
      return [
        spec.plan
          ? openai({
              baseUrl: `${baseUrl}/backend-api/codex`,
              plan: async () => ({ accessToken: 'access-1', accountId: 'acct-1' }),
              ...via,
            })
          : openai({ ...apiKey, baseUrl, ...via }),
      ]
    return [
      spec.plan
        ? anthropic({ baseUrl, plan: async () => 'access-1', ...via })
        : anthropic({ ...apiKey, baseUrl, ...via }),
    ]
  }

  /** A fresh directory for a workspace, resolved as the workspace reports it. */
  async function temporary() {
    const dir = await Fs.realpath(
      await Fs.mkdtemp(Path.join(Os.tmpdir(), 'zeptos-differential-ws-')),
    )
    temporaries.push(dir)
    return dir
  }

  /** The plugin a `client` operation's spec describes. */
  function plugin(spec: Spec) {
    const slot = spec.slot ? { [spec.slot]: spec.slot === 'codeMode' ? true : {} } : {}
    const files = spec.files ? { sandbox: { files: spec.files } } : {}
    const configures = spec.tools || spec.slot || spec.workspace || spec.files
    return Plugin.from({
      ...(spec.clientActions ? { clientActions: () => ({}) } : {}),
      ...(configures
        ? {
            config: async (context: Plugin.Context) => ({
              ...slot,
              ...files,
              ...(spec.tools
                ? {
                    tools: spec.tools.map((name) => ({
                      description: name,
                      inputSchema: { type: 'object' },
                      name,
                    })),
                  }
                : {}),
              ...(spec.workspace === 'hang' ? { workspace: hanging() } : {}),
              ...(spec.workspace === 'sandbox' ? { workspace: await sandbox(context) } : {}),
            }),
          }
        : {}),
      id: spec.id,
      ...(spec.noOp ? {} : { ops: { tool: tool(spec) } }),
    })
  }

  /**
   * The real workspace in the system's temporary directory, which logs `sandbox ran NAME` for each
   * call it forwards, so a case reads which workspace ran it.
   */
  async function sandbox(context: Plugin.Context): Promise<Plugin.Workspace> {
    const root = await Fs.realpath(Os.tmpdir())
    const real = (await workspacePlugin({ root }).config!(context)).workspace!
    return {
      ...real,
      run: (call) => {
        log.push(`sandbox ran ${call.name}`)
        return real.run(call)
      },
    }
  }

  /** A workspace whose calls never end, until their signal aborts. */
  function hanging(): Plugin.Workspace {
    return {
      environment: { isGit: false, osVersion: '', platform: 'linux', shell: 'bash', workdir: '/' },
      run: (call) => {
        signals.push(call.signal)
        signalled()
        return new Promise<never>(() => {})
      },
    }
  }

  /** The `weather` host tool, which answers `value`, throws, or records the call it received. */
  function weather(spec: Weather) {
    return tools({
      call: async (call) => {
        if (spec.delayMs) await new Promise((resolve) => setTimeout(resolve, spec.delayMs))
        if (spec.record)
          log.push(
            `call ${call.callId} ${call.requestId} ${call.sessionId} ${call.signal.aborted} ` +
              JSON.stringify(call.input),
          )
        const session = sessions.get('a')
        if (spec.steer && session) {
          // The prompt is steered into the request while the call runs.
          const steered = await session.send({ prompt: spec.steer, requestId: 'r2', steer: true })
          log.push(`steer r2 ${steered.status} ${await session.steer({ requestId: 'r2' })}`)
        }
        if (spec.throws) throw new Error(spec.throws)
        return spec.value ?? 'Sunny, 21 °C'
      },
      definitions: [
        {
          description: 'Returns the weather in a city.',
          effect: 'none',
          inputSchema: { properties: { city: { type: 'string' } }, type: 'object' },
          name: 'weather',
        },
      ],
    })
  }

  /** The tool of a plugin spec: `hang`, `route`, or one that answers `ok`. */
  function tool(spec: { hang?: boolean; never?: boolean; route?: readonly string[] }) {
    if (spec.hang) return hang
    // A call that never settles and ignores its signal, as a host that crashed mid-call.
    if (spec.never)
      return () => {
        started++
        if (started >= target) reached()
        return new Promise<string>(() => {})
      }
    const route = spec.route
    if (!route) return () => 'ok'
    // The user speaks while the tool runs, so the words steer into the running request.
    return async () => {
      const voice = voices.get('a')!
      const before = heard.filter((entry) => entry.event === 'routed').length
      const routed = new Promise<void>((resolve) => {
        onHeard = () => {
          if (heard.filter((entry) => entry.event === 'routed').length > before) resolve()
        }
      })
      for (const event of route) voice.receive(event)
      await routed
      onHeard = () => {}
      return 'Sunny, 21C'
    }
  }
}

/** A provider as a `client` operation writes it. */
type ProviderSpec = {
  /** The key, which a function returns. */
  apiKey?: string
  /** The header the logging transport reads, which adds the transport. */
  header?: string
  id: 'anthropic' | 'gateway' | 'openai' | 'openaiCompatible'
  /** Whether the provider signs in with a plan. */
  plan?: boolean
}

/**
 * Headers each transport adds on its own: `std.http`'s, `fetch`'s, and URLSession's. A
 * `recorded` body also names the machine facts a prompt holds (date, platform, shell, timezone),
 * and its headers drop Claude's `x-stainless-*` runtime facts, which name the host's language.
 */
const transportHeaders = [
  'accept-encoding',
  'accept-language',
  'connection',
  'content-length',
  'host',
  'sec-fetch-mode',
  'user-agent',
]

/** A plugin as a `client` operation writes it. */
type Spec = {
  clientActions?: boolean
  /** The files of a sandbox slot (`sandbox({ files })`), by path. */
  files?: Readonly<Record<string, string>>
  hang?: boolean
  id: string
  never?: boolean
  noOp?: boolean
  route?: readonly string[]
  /** A configuration slot the plugin sets: `codeMode` to true, the others to an empty object. */
  slot?: 'codeMode' | 'sandbox' | 'stream'
  tools?: readonly string[]
  workspace?: 'hang' | 'sandbox'
}

/** The `weather` tool of a `client` operation. */
type Weather = {
  delayMs?: number
  record?: boolean
  steer?: string
  throws?: string
  value?: unknown
}

/** An event as an `on` listener logs it: its type and the fields a case compares. */
function heardEvent(event: Event.Event, live: boolean): string {
  const prefix = live ? 'live ' : ''
  if (event.type === 'model.attempt.retrying')
    return `${prefix}${event.type} ${event.payload.errorClass}: ${event.payload.error}`
  if (event.type === 'run.yielded') return `${prefix}${event.type} ${event.payload.modelCallIndex}`
  if (event.type === 'model.compaction.started') {
    const started = event.payload
    return (
      `${prefix}${event.type} ${started.activeContextTokens} ${started.afterModelCallIndex} ` +
      `${started.autoCompactTokenLimit}`
    )
  }
  if (event.type === 'assistant.delta' || event.type === 'assistant.message')
    return `${prefix}${event.type} ${event.payload.text}`
  if (event.type === 'tool.input.delta') return `${prefix}${event.type} ${event.payload.text}`
  return `${prefix}${event.type} ${event.requestId}`
}

/** `text` with its random 43-character values and the callback port written as placeholders. */
function unrandom(text: string): string {
  return text.replace(/[\w-]{43}/g, '<random>').replace(/localhost(%3A|:)\d+/g, 'localhost$1<port>')
}

/** The value at `path` in `value`, where a negative index counts from the end of an array. */
function pick(value: unknown, path: readonly (number | string)[]): unknown {
  let at = value
  for (const step of path) {
    if (Array.isArray(at) && typeof step === 'number') at = at.at(step)
    else if (at && typeof at === 'object') at = (at as Record<string, unknown>)[step]
    else return null
  }
  return at ?? null
}

/** The provider an operation names. */
function provider(op: Op): Provider.Provider {
  const apiKey = op.apiKey as string | undefined
  const plan = op.plan as string | undefined
  if (op.provider === 'anthropic')
    return anthropic({ ...(apiKey ? { apiKey } : {}), ...(plan ? { plan: () => plan } : {}) })
  if (op.provider === 'openai')
    return openai({
      ...(apiKey ? { apiKey } : {}),
      ...(plan ? { plan: () => ({ accessToken: plan, accountId: 'acct' }) } : {}),
    })
  if (op.provider === 'openaiCompatible')
    return openaiCompatible({
      ...(apiKey ? { apiKey } : {}),
      baseUrl: op.baseUrl as string,
      ...(op.id ? { id: op.id as string } : {}),
    })
  return ollama()
}

/** A provider's base URL, id, plan flag, and the headers it adds to a request. */
async function describe(entry: Provider.Provider) {
  const headers = new Headers(
    await entry.headers?.({
      body: new Uint8Array(),
      headers: new Headers(),
      method: 'POST',
      session: 's',
      signal: new AbortController().signal,
      url: entry.baseUrl,
    }),
  )
  return {
    baseUrl: entry.baseUrl,
    headers: Object.fromEntries([...headers.entries()].sort()),
    id: entry.id,
    plan: entry.plan ?? false,
  }
}
