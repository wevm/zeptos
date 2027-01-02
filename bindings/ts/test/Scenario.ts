/**
 * Runs the scenarios of `tests/scenarios/scenarios.json` through the package on the wasm engine,
 * as `zig build scenarios` runs them through the Zig SDK, and writes each one's transcript in the
 * same shape, so both bindings check against the same goldens in `tests/scenarios/golden`.
 * The transcript and its two normalizations are described in `tests/scenarios/scenarios.zig`.
 * @module
 */
import * as Fs from 'node:fs/promises'
import * as Os from 'node:os'
import * as Path from 'node:path'
import { Client, type Event, type Hook, Provider, type Session, Store } from 'zeptos/lite'
import * as ChildProcess from 'node:child_process'
import { codeMode, hand, mcp, sandbox, trajectory, workspace } from 'zeptos/plugins'
import { anthropic, deepseek, google, openai, openaiCompatible, xai } from 'zeptos/providers'
import { http } from 'zeptos/transports'
import { Image } from 'zembed'
import * as Replay from './Replay.js'
import { tools } from './Tools.js'

const root = new URL('../../../', import.meta.url)
const zeptos = Path.join(root.pathname, 'zig-out/bin/zeptos')

/** One scenario: a fixture, a session's options, and the steps a binding takes. */
export type Scenario = {
  /**
   * Code Mode, the default, which runs `exec` cells in a Zembed sandbox in both bindings. Other
   * scenarios run direct calls with `orchestration: 'direct'`.
   */
  codeMode?: boolean | undefined
  /** The files the sandbox starts with (`sandbox({ files })`), by path under `/workspace`. */
  files?: Readonly<Record<string, string>> | undefined
  /** The cells' step budget (`sandbox({ interruptChecks })`), the default when undefined. */
  interruptChecks?: number | undefined
  /** The setup scripts of the sandbox's image (`sandbox({ image })`), built with `Image.build`. */
  image?: readonly string[] | undefined
  /** The model call deadlines, such as a short stall timeout for a stalled stream. */
  deadlines?:
    | {
        attemptMs?: number | undefined
        stallMs?: number | undefined
        toolMs?: number | undefined
      }
    | undefined
  /** The fixture under `tests/fixtures` that `zeptos-mock` replays. */
  fixture: string
  /**
   * How the first requests to the provider fail, in order: `offline` as on a machine without a
   * network, and `host` as an unreachable host on one that has a network.
   */
  refused?: readonly ('host' | 'offline')[] | undefined
  /** The most model calls in one turn (`limits.modelCalls`), the default when undefined. */
  modelCalls?: number | undefined
  /**
   * The client's listeners in order (`ListenerSpec`). The transcript then records every event a
   * listener read, in order, under `asked`.
   */
  listeners?: readonly ListenerSpec[] | undefined
  /**
   * The `hand()` plugin on a native `zeptos hand` named `h1` whose workspace is the root, over its
   * stdin and stdout (`stdio`) or a WebSocket to `zeptos hand --listen` (`listen`). The hand serves the
   * workspace, so `workspace` then only writes the root's files. With `lazy`, each hand in `ids`
   * declares its workspace and appends its process id to `starts` as it starts. One in
   * `misplaced` declares the root, which it does not report.
   */
  hand?:
    | {
        /** The `cells` option of every hand. */
        cells?: 'brain' | 'hand' | undefined
        /** What the hands in `ids` are good for, by id. */
        describe?: Readonly<Record<string, string>> | undefined
        ids?: readonly string[]
        lazy?: { idleMs: number; misplaced: readonly string[] } | undefined
        transport?: 'listen' | 'stdio' | undefined
      }
    | undefined
  /** How `zeptos-mock` answers requests, as `Replay.start`'s `mode`. */
  mode?: 'replay' | 'script' | undefined
  /** The scenario's name, which names its golden. */
  name: string
  /** What the scenario shows, for a reader. */
  note?: string | undefined
  /** The `eagerCalls` option, `false` when undefined. */
  eagerCalls?: boolean | undefined
  /** The `parallelTools` option, `false` when undefined. */
  parallelTools?: boolean | undefined
  /** Sessions send at once, as agents do: the requests go by session. */
  concurrent?: boolean | undefined
  /**
   * The client of an agent tree has `acme` too, which `spawn_agent` then lists. A client without a
   * tree always has it.
   */
  mixed?: boolean | undefined
  /** The `permissionMode` option, `bypass` when undefined. */
  permissionMode?: 'ask' | 'bypass' | undefined
  /**
   * `allow` answers every permit in `ask` mode with allow. Without it every gated call is denied.
   */
  permit?: 'allow' | undefined
  /** The provider the client sends to, `anthropic` when undefined. */
  provider?:
    | 'acme'
    | 'anthropic'
    | 'deepseek'
    | 'google'
    | 'openai'
    | 'openaiCompatible'
    | 'xai'
    | undefined
  /** The options of the scenario's first session. */
  session: {
    compaction?: { windowTokens: number } | undefined
    hand?: string | undefined
    effort?: 'high' | 'low' | 'max' | 'medium' | 'minimal' | 'none' | 'xhigh' | undefined
    harness?: 'claude' | 'codex' | 'gemini' | 'generic' | 'grok' | 'plain' | undefined
    id: string
    /** The session holds its lease and serves `inbox` steps. @default true, since it has a store */
    inbox?: boolean | undefined
    maxDepth?: number | undefined
    maxTokens?: number | undefined
    model?: string | undefined
    /** Whether each call of a cell sends its own events. */
    nestedEvents?: boolean | undefined
    outputSchema?: Record<string, unknown> | undefined
    /** Whether `parent` and `root` name agents in the tree's messages. */
    relativeAddressing?: boolean | undefined
    agentLabels?: readonly string[] | undefined
    system?: string | undefined
  }
  /** The steps the binding takes, in order. */
  /**
   * The `mcp()` plugin on real servers: each is `zeptos-mock mcp` on a recorded fixture under
   * `tests/fixtures`, over its stdin and stdout (`stdio`) or over Streamable HTTP at `/mcp`.
   */
  mcp?:
    | {
        servers: readonly { fixture: string; name: string }[]
        transport: 'http' | 'stdio'
      }
    | undefined
  steps: readonly Step[]
  /**
   * The `trajectory()` plugin. The transcript then holds the session's ATIF trajectory with
   * version `0.0.0`, read once the session settles.
   */
  trajectory?: boolean | undefined
  /** The MCP servers whose tools `tools` holds. */
  servers?: readonly { instructions?: string | undefined; name: string }[] | undefined
  /** The workspace plugin's `rules`, with the workspace's `home` directory as the user's `HOME`. */
  rules?: boolean | undefined
  /** The workspace plugin's `sharedSkills`. */
  sharedSkills?: boolean | undefined
  /**
   * The store refuses `times` appends to scopes that start with `prefix` once `after` such appends
   * succeeded, or with `rows` once they wrote `after` rows, as a store that went away does.
   * With `torn` the append that reaches `after` rows keeps those it has room for, as a process
   * killed between two rows leaves them.
   */
  storeFails?:
    | {
        after: number
        prefix: string
        rows?: boolean | undefined
        times?: number | undefined
        torn?: boolean | undefined
      }
    | undefined
  /** Host tools the client declares with `tools()`. */
  tools?: readonly ToolSpec[] | undefined
  /** Files the workspace holds before the first step, by path. */
  workspace?: Readonly<Record<string, string>> | undefined
}

/**
 * One listener: its event, the tools or session sources it answers for, joined by `|`, and the
 * answers it returns in turn, the last for every later event. A `null` answer makes it throw. The
 * client adds it once the ones before it read `after` events.
 */
type ListenerSpec = {
  after?: number | undefined
  answers: readonly (Record<string, unknown> | null)[]
  for?: string | undefined
  on: Hook.Event | 'error'
}

/** A tool the scenario declares, which answers every call with `result`. */
type ToolSpec = {
  /** How long each call takes. */
  delayMs?: number | undefined
  description: string
  effect?: 'external' | 'idempotent' | 'none' | undefined
  inputSchema: Record<string, unknown>
  isError?: boolean | undefined
  name: string
  result?: string | undefined
  /** The results of the tool's calls in turn, the last for every later call, in place of `result`. */
  results?: readonly string[] | undefined
  /** The MCP server that serves the tool. `result` is then its `CallToolResult` as JSON text. */
  server?: string | undefined
  waits?: boolean | undefined
}

/** One step. Exactly one field is set, but for `crashes` beside `reopen`. */
type Step = {
  cancel?: { note?: boolean | undefined; requestId?: string | undefined } | undefined
  /** `session.child.create`, whose node the results record without its status, which may move. */
  child?:
    | {
        model?: string | undefined
        parentId?: number | undefined
        /** The child's turn ends without a word to its parent. */
        private?: boolean | undefined
        prompt: string
        provider?: string | undefined
        requestId: string
      }
    | undefined
  childSend?: { id: number; prompt: string; requestId: string } | undefined
  childWait?: { id: number; requestId: string } | undefined
  compact?: true | undefined
  /**
   * With `reopen`, how many holders stopped in the open turn before the one that just closed. The
   * lease then reads as one that ran out, as after a crash.
   */
  crashes?: number | undefined
  /** `client.inbox.send` to the session from the same client, whose answer the results record. */
  inbox?:
    | {
        agent?: number | undefined
        attachments?: Session.send.Attachment[] | undefined
        meta?: Readonly<Record<string, unknown>> | undefined
        prompt: string
        requestId?: string | undefined
        steer?: boolean | undefined
      }
    | undefined
  /** With `reopen`, the model the session opens on in place of its own. */
  model?: string | undefined
  /** With `reopen`, the provider the session opens on. `acme` is the client's second provider. */
  provider?: 'acme' | 'google' | undefined
  reopen?: true | undefined
  send?:
    | {
        attachments?: Session.send.Attachment[] | undefined
        meta?: Readonly<Record<string, unknown>> | undefined
        hand?: string
        prompt: string
        requestId: string
        steer?: boolean | undefined
      }
    | undefined
  settings?: { model: string } | undefined
  steer?: string | undefined
  until?: { count?: number | undefined; event: string } | undefined
  wait?: string | undefined
  /** `session.yield()`, which stops the session at a safe point and disposes it. */
  yield?: true | undefined
}

/** The scenarios. */
export const all = JSON.parse(
  await Fs.readFile(new URL('tests/scenarios/scenarios.json', root), 'utf8'),
) as readonly Scenario[]

/** The golden transcript of `name`, parsed. */
export async function golden(name: string): Promise<unknown> {
  return JSON.parse(await Fs.readFile(new URL(`tests/scenarios/golden/${name}.json`, root), 'utf8'))
}

/** Writes a transcript that differs from its golden to `/tmp/zeptos-scenarios/ts/<name>.json`. */
export async function write(name: string, transcript: string): Promise<void> {
  await Fs.mkdir('/tmp/zeptos-scenarios/ts', { recursive: true })
  await Fs.writeFile(`/tmp/zeptos-scenarios/ts/${name}.json`, `${transcript}\n`)
}

/**
 * The provider every runner defines for the `defined-*` scenarios, with one model on each protocol
 * and Messages at a path of its own. Its `gemini-helium` has the id of a model of `google`.
 */
const acme = Provider.define({
  baseUrl: 'https://api.acme.example/v1',
  endpoints: {
    'anthropic-messages': 'https://api.acme.example/anthropic',
    'gemini-interactions': 'https://api.acme.example/v1beta',
    'openai-responses': 'https://api.acme.example/v1',
  },
  id: 'acme',
  models: {
    'acme-chat': { contextWindow: 200_000 },
    'acme-claude': { protocol: 'anthropic-messages' },
    'acme-claude-long': { contextWindow: 1_000_000, protocol: 'anthropic-messages' },
    'acme-claude-small': { contextWindow: 100_000, protocol: 'anthropic-messages' },
    'acme-gpt': { protocol: 'openai-responses' },
    'acme-long': { contextWindow: 1_000_000 },
    'acme-priced': { price: '2/10/0.2>1000:4/15/0.4' },
    'gemini-helium': { protocol: 'gemini-interactions' },
  },
})

/** Runs `scenario` and returns its transcript. */
export async function run(scenario: Scenario): Promise<unknown> {
  // As long as the Zig side's `/tmp/zeptos-scenarios-zig`, so journal rows match in length.
  const base = `/tmp/zeptos-scenarios-wsm/${scenario.name}`
  const record = Path.join(base, 'record')
  await Fs.rm(base, { force: true, recursive: true })
  await Fs.mkdir(record, { recursive: true })
  await Fs.mkdir(Path.join(base, 'root'))
  const workdir = await Fs.realpath(Path.join(base, 'root'))
  for (const [name, content] of Object.entries(scenario.workspace ?? {})) {
    await Fs.mkdir(Path.dirname(Path.join(workdir, name)), { recursive: true })
    await Fs.writeFile(Path.join(workdir, name), content)
  }
  // Scenarios run one at a time, so each sets the home directory its own session reads.
  if (scenario.rules) {
    delete process.env.CODEX_HOME
    process.env.HOME = Path.join(workdir, 'home')
  }

  const server = await Replay.start({ fixture: scenario.fixture, mode: scenario.mode, record })
  // Each refused request fails as Node's `fetch` does, worded as the Zig host words it.
  const unsent = [...(scenario.refused ?? [])]
  const transport = http({
    async fetch(url, init) {
      const refused = unsent.shift()
      if (!refused) return fetch(url, init)
      const [code, text] =
        refused === 'offline'
          ? ['EAI_AGAIN', 'NetworkUnreachable']
          : ['EHOSTUNREACH', 'HostUnreachable']
      throw new TypeError(`RequestFailed: ${text}`, { cause: Object.assign(new Error(), { code }) })
    },
  })
  const options = {
    apiKey: 'test-key',
    baseUrl: server.url,
    ...(scenario.refused ? { transport } : {}),
  }
  const second = acme({ ...options, baseUrl: `${server.url}/v1` })
  const provider = (() => {
    if (scenario.provider === 'google') return google(options)
    if (scenario.provider === 'openai') return openai(options)
    if (scenario.provider === 'acme') return second
    if (scenario.provider === 'deepseek') return deepseek(options)
    if (scenario.provider === 'openaiCompatible') return openaiCompatible(options)
    if (scenario.provider === 'xai') return xai(options)
    return anthropic(options)
  })()

  // A store that forwards to a memory store and remembers each scope written, so the transcript
  // holds every row.
  const memory = Store.memory()
  const scopes = new Set<string>()
  // The Zig runner's `Failing`.
  let appended = 0
  let refused = 0
  const store = Store.from({
    append(scope, expected, rows) {
      const fails = scenario.storeFails
      if (fails && scope.startsWith(fails.prefix)) {
        if (appended >= fails.after && refused < (fails.times ?? Infinity)) {
          refused += 1
          throw new Error('unavailable')
        }
        const room = fails.after - appended
        if (fails.torn && refused < (fails.times ?? Infinity) && rows.length > room) {
          appended = fails.after
          refused += 1
          return Promise.resolve(memory.append(scope, expected, rows.slice(0, room))).then(() =>
            Promise.reject(new Error('unavailable')),
          )
        }
        appended += fails.rows ? rows.length : 1
      }
      scopes.add(scope)
      return memory.append(scope, expected, rows)
    },
    read: (scope, from, limit) => memory.read(scope, from, limit),
  })

  // The Zig runner's `listen`: the URL comes from the line the hand prints first.
  const listener =
    scenario.hand?.transport === 'listen'
      ? ChildProcess.spawn(
          zeptos,
          ['hand', '--listen', '127.0.0.1:0', '--name', 'h1', '--token', 't', '-C', workdir],
          { stdio: ['ignore', 'ignore', 'pipe'] },
        )
      : undefined
  const url = listener
    ? await new Promise<string>((resolve, reject) => {
        let text = ''
        listener.stderr!.on('data', (chunk: Buffer) => {
          text += chunk.toString()
          const at = /listening on (\S+)/.exec(text)
          if (at) resolve(`ws://${at[1]}`)
        })
        listener.once('exit', () => reject(new Error(`zeptos hand exited: ${text}`)))
      })
    : undefined
  // An HTTP server's mock runs until the transcript, as each server's requests are checked.
  const mcpServers = await Promise.all(
    (scenario.mcp?.servers ?? []).map(async (spec) => {
      const fixture = new URL(`tests/fixtures/${spec.fixture}`, root).pathname
      if (scenario.mcp?.transport === 'stdio')
        return {
          mock: undefined,
          server: {
            args: ['mcp', fixture],
            command: process.env.ZEPTOS_MOCK ?? new URL('zig-out/bin/zeptos-mock', root).pathname,
            name: spec.name,
          },
        }
      const mock = await Replay.start({ fixture: spec.fixture, mode: 'mcp' })
      return { mock, server: { name: spec.name, url: `${mock.url}/mcp` } }
    }),
  )
  const specs = scenario.tools ?? []
  // The calls each tool answered, for a tool with `results`.
  const calls = new Map<string, number>()
  // Every event a listener read, in order, as `Asked` in `tests/scenarios/scenarios.zig` records it.
  const asked: unknown[] = []
  const client = Client.create({
    ...(scenario.deadlines ? { deadlines: scenario.deadlines } : {}),
    ...(scenario.modelCalls ? { limits: { modelCalls: scenario.modelCalls } } : {}),
    // A fixed seed keeps each retry's wait the same in both bindings and in the goldens.
    retrySeed: 0,
    eagerCalls: scenario.eagerCalls ?? false,
    parallelTools: scenario.parallelTools ?? false,
    permissionMode: scenario.permissionMode ?? 'bypass',
    ...(scenario.permit === 'allow' ? { permit: () => undefined } : {}),
    plugins: [
      // The plugin asks for Code Mode, as the Zig runner's does, so a session without a
      // workspace runs it too.
      ...(scenario.codeMode || scenario.interruptChecks !== undefined
        ? [
            codeMode(),
            sandbox({
              files: scenario.files,
              ...(scenario.image ? { image: await Image.build({ scripts: scenario.image }) } : {}),
              interruptChecks: scenario.interruptChecks,
            }),
          ]
        : []),
      ...(scenario.hand?.ids?.map((id) => {
        const command = `${zeptos} hand --stdio -C ${workdir}/${id}`
        const description = scenario.hand?.describe?.[id]
        const lazy = scenario.hand?.lazy
        const cells = scenario.hand?.cells
        if (!lazy) return hand({ cells, command, description, id, root: workdir })
        return hand({
          cells,
          command: `echo $$ >> ${workdir}/${id}/starts && exec ${command}`,
          description,
          id,
          idleMs: lazy.idleMs,
          root: workdir,
          workspace: lazy.misplaced.includes(id) ? workdir : `${workdir}/${id}`,
        })
      }) ?? []),
      ...(scenario.hand && !scenario.hand.ids
        ? [
            url
              ? hand({ cells: scenario.hand.cells, root: workdir, token: 't', url })
              : hand({
                  cells: scenario.hand.cells,
                  command: `${zeptos} hand --stdio --name h1 -C ${workdir}`,
                  root: workdir,
                }),
          ]
        : []),
      // A hand serves the workspace itself, so the root's files reach it through the hand.
      ...(scenario.workspace && !scenario.hand
        ? [
            workspace({
              root: workdir,
              rules: scenario.rules,
              sharedSkills: scenario.sharedSkills,
            }),
          ]
        : []),
      ...(scenario.mcp ? [mcp({ servers: mcpServers.map((entry) => entry.server) })] : []),
      ...(scenario.trajectory ? [trajectory()] : []),
      ...(specs.length > 0
        ? [
            tools({
              async call(call) {
                const spec = specs.find((entry) => entry.name === call.name)
                if (!spec) throw new Error('UnknownTool')
                const n = calls.get(spec.name) ?? 0
                calls.set(spec.name, n + 1)
                if (spec.delayMs) await new Promise((resolve) => setTimeout(resolve, spec.delayMs))
                const result = spec.results
                  ? spec.results[Math.min(n, spec.results.length - 1)]!
                  : (spec.result ?? '')
                if (spec.isError) throw new Error(result)
                return result
              },
              definitions: specs.map((spec) => ({
                description: spec.description,
                effect: spec.effect ?? 'external',
                inputSchema: spec.inputSchema,
                name: spec.name,
                ...(spec.server === undefined ? {} : { server: spec.server }),
                waits: spec.waits,
              })),
              ...(scenario.servers ? { servers: scenario.servers } : {}),
            }),
          ]
        : []),
    ],
    providers:
      provider === second || (scenario.session.maxDepth && !scenario.mixed)
        ? [provider]
        : [provider, second],
    store,
  })
  if (scenario.listeners) addListeners(client, { log: asked, specs: scenario.listeners })

  const sessionOptions = {
    compaction: scenario.session.compaction,
    effort: scenario.session.effort,
    hand: scenario.session.hand,
    harness: scenario.session.harness,
    id: scenario.session.id,
    inbox: scenario.session.inbox,
    maxDepth: scenario.session.maxDepth,
    orchestration: scenario.codeMode ? undefined : ('direct' as const),
    maxTokens: scenario.session.maxTokens,
    model: scenario.session.model,
    nestedEvents: scenario.session.nestedEvents,
    outputSchema: scenario.session.outputSchema,
    provider: undefined as 'acme' | undefined,
    relativeAddressing: scenario.session.relativeAddressing,
    agentLabels: scenario.session.agentLabels,
    system: scenario.session.system,
  }
  // How many events of each type the session emitted, for `until`, and who waits on a count.
  const seen = new Map<string, number>()
  let notify = () => {}
  const open = async () => {
    const session = await client.session.create(sessionOptions)
    session.on('events', (events: readonly Event.Event[]) => {
      for (const event of events) seen.set(event.type, (seen.get(event.type) ?? 0) + 1)
      notify()
    })
    return session
  }
  let session: Session.Session = await open()

  const results: unknown[] = []
  for (const step of scenario.steps) {
    // A step the session refuses reads as the Zig SDK's name for its error (`refusals`).
    try {
      if (step.send) await session.send(step.send)
      else if (step.wait) results.push(outcome(await session.wait({ requestId: step.wait })))
      else if (step.child) {
        const { private: own, ...rest } = step.child
        const node = await session.child.create({
          ...rest,
          ...(own ? { completion: 'host' as const } : {}),
        })
        const { harness, id, model, provider } = node
        results.push({ child: { harness, id, model, provider } })
      } else if (step.childSend) await session.child.send(step.childSend)
      else if (step.childWait) {
        // The first turn has a request once it starts.
        await session.settle()
        results.push(outcome(await session.child.wait(step.childWait)))
      } else if (step.steer) await session.steer({ requestId: step.steer })
      else if (step.cancel) {
        const { note, requestId } = step.cancel
        if (requestId) await session.cancel({ note, requestId })
        else await session.cancel()
      } else if (step.compact) await session.compact()
      else if (step.settings) await session.settings(step.settings)
      else if (step.inbox) {
        const inbox = step.inbox
        results.push({
          inbox: await client.inbox.send({
            agent: inbox.agent,
            attachments: inbox.attachments,
            meta: inbox.meta,
            prompt: inbox.prompt,
            requestId: inbox.requestId,
            sessionId: scenario.session.id,
            steer: inbox.steer,
          }),
        })
      } else if (step.until) {
        const until = step.until
        await new Promise<void>((resolve) => {
          notify = () => {
            if ((seen.get(until.event) ?? 0) >= (until.count ?? 1)) resolve()
          }
          notify()
        })
      } else if (step.yield) await session.yield()
      else if (step.reopen) {
        await session.dispose()
        if (step.crashes !== undefined) {
          const scope = `inbox/${scenario.session.id}`
          const { length } = await memory.read(scope, 0, 1000)
          const lease = { crashes: step.crashes, lease: 'gone', open: [], until: 1 }
          await memory.append(scope, length, [JSON.stringify(lease)])
        }
        if (step.model) sessionOptions.model = step.model
        // Without a provider the session opens on the client's first, which is `google` here.
        if (step.provider) sessionOptions.provider = step.provider === 'acme' ? 'acme' : undefined
        session = await open()
      } else throw new Error(`empty step in ${scenario.name}`)
    } catch (error) {
      const key = (() => {
        if (!(error instanceof Error)) return ''
        if (error.name === 'Session.CommandError' && 'code' in error)
          return `${error.name} ${String(error.code)}`
        if (error.message.includes('`provider`')) return `${error.name} provider`
        return error.name
      })()
      const name = refusals[key]
      if (!name) throw error
      results.push({ error: name })
    }
  }
  if (session.status !== 'closed') await session.settle()
  // The plugin's namespace, which the session's type has only when the plugin list is static.
  const folded = scenario.trajectory
    ? await (session as unknown as { trajectory: trajectory.Actions }).trajectory.get({
        version: '0.0.0',
      })
    : undefined
  await session.dispose()
  await client.dispose()
  listener?.kill()
  await server.close()
  for (const entry of mcpServers) await entry.mock?.close()

  const requests: unknown[] = []
  for (let index = 0; ; index++) {
    const text = await Fs.readFile(Path.join(record, `req-${index}.json`), 'utf8').catch(
      () => undefined,
    )
    if (text === undefined) break
    const entry = JSON.parse(text) as { body: string; method: string; path: string }
    requests.push({
      method: entry.method,
      path: entry.path,
      body: entry.body === '' ? null : JSON.parse(entry.body),
    })
  }

  const fix = (value: unknown) => normalize(value, workdir)
  const order = (a: string, b: string) => {
    if (a < b) return -1
    return a > b ? 1 : 0
  }

  // Each scope under its normalized name, sorted, and a name that normalizes alike, such as two
  // agents' journals, ordered by its rows and numbered.
  // Lease rows hold wall-clock deadlines, so the inbox is compared by the answers.
  const scoped = await Promise.all(
    [...scopes]
      .filter((scope) => !scope.startsWith('inbox/'))
      .map(async (scope) => {
        const own = /\/([0-9a-f]{32})$/.exec(scope)?.[1]
        const all = (await memory.read(scope, 0, Number.MAX_SAFE_INTEGER))
          .map((row) => {
            if (scope.startsWith('journal/')) return journalRow(row)
            return scope.startsWith('log/') ? eventRow(row) : JSON.parse(row)
          })
          // An agent's own rows can name its random session id, as codex item ids do.
          .map((row) => (own ? JSON.parse(JSON.stringify(row).replaceAll(own, '<hex>')) : row))
        // Agents change their nodes at once, so the order of a tree's rows varies, and its last row
        // for each node does not.
        const rows = fix(scenario.concurrent && scope.startsWith('tree/') ? lastByNode(all) : all)
        const name = scope.replace(/^(child|journal|log|owner)\/[0-9a-f]{32}$/, '$1/<hex>')
        return { name: fix(name) as string, rows, text: JSON.stringify(rows) }
      }),
  )
  scoped.sort((a, b) => order(a.name, b.name) || order(a.text, b.text))
  const saved: Record<string, unknown> = {}
  scoped.forEach((scope, index) => {
    const same = scoped.slice(0, index).filter((earlier) => earlier.name === scope.name).length
    saved[same === 0 ? scope.name : `${scope.name}#${same}`] = scope.rows
  })
  await Fs.rm(base, { force: true, recursive: true })

  return {
    requests: scenario.concurrent ? bySession(requests, fix) : fix(requests),
    results: fix(results),
    ...(scenario.listeners ? { asked: fix(asked) } : {}),
    store: saved,
    ...(folded ? { trajectory: fix(folded) } : {}),
  }
}

/** Adds a scenario's `listeners` to `client`, which record into `log`. */
function addListeners(client: Client.Client, options: addListeners.Options) {
  const { log } = options
  const waiting = [...options.specs]
  const read = (entry: unknown) => {
    log.push(entry)
    addDue()
  }
  const add = (spec: ListenerSpec) => {
    if (spec.on === 'error') {
      client.on('error', (failure) => read({ on: 'error', event: failure.event }))
      return
    }
    const names = spec.for?.split('|')
    let calls = 0
    // A spec's answers are data, so each one's type is checked by the client as it answers.
    const listener = (event: Partial<Record<string, unknown>>): never => {
      const subject = event.tool ?? event.source
      if (names && !names.includes(String(subject))) return undefined as never
      read(record(spec.on, event))
      const answer = spec.answers[Math.min(calls, spec.answers.length - 1)]
      calls += 1
      if (!answer) throw new Error('The scenario fails this listener.')
      return answer as never
    }
    client.on(spec.on, listener)
  }
  const addDue = () => {
    const due = waiting.filter((spec) => (spec.after ?? 0) <= log.length)
    for (const spec of due) {
      waiting.splice(waiting.indexOf(spec), 1)
      add(spec)
    }
  }
  addDue()
}

declare namespace addListeners {
  type Options = { log: unknown[]; specs: readonly ListenerSpec[] }
}

/** An event without its session, in the order the Zig runner writes the fields. */
function record(on: string, event: Partial<Record<string, unknown>>) {
  const names = [
    'agentId',
    'callId',
    'command',
    'continued',
    'input',
    'message',
    'prompt',
    'result',
    'source',
    'tool',
  ]
  const entries = names.filter((name) => event[name] !== undefined)
  return { on, ...Object.fromEntries(entries.map((name) => [name, event[name]])) }
}

/** The last of `rows` for each `node`, by node. */
function lastByNode(rows: readonly { node: number }[]) {
  const last = new Map<number, unknown>()
  for (const row of rows) last.set(row.node, row)
  return [...last.entries()].sort((a, b) => a[0] - b[0]).map((entry) => entry[1])
}

/**
 * The requests by session, as `bySession` in `tests/scenarios/scenarios.zig` sorts them: by
 * `metadata.user_id` on the claude harness, `prompt_cache_key` on the codex harness, the first
 * message after the environment over Chat Completions, and the first message over Interactions and
 * on the plain harness, whose requests name no session.
 */
function bySession(requests: readonly unknown[], fix: (value: unknown) => unknown) {
  const groups = new Map<string, readonly unknown[]>()
  for (const request of requests) {
    const body = (
      request as {
        body: {
          input?: readonly { content: readonly { text: string }[] }[]
          messages?: readonly {
            content: string | readonly { text: string }[]
            role: string
          }[]
          metadata?: { user_id: string }
          prompt_cache_key?: string
        }
      }
    ).body
    const session = (() => {
      if (body.prompt_cache_key !== undefined) return body.prompt_cache_key
      if (body.metadata)
        return (JSON.parse(body.metadata.user_id) as { session_id: string }).session_id
      if (body.input) return body.input[0]!.content[0]!.text

      const [first, second] = body.messages!.filter((message) => message.role === 'user')
      return typeof first!.content === 'string'
        ? (second!.content as string)
        : first!.content[0]!.text
    })()
    groups.set(session, [...(groups.get(session) ?? []), request])
  }
  // A codex agent's requests name its random session id throughout.
  for (const [session, group] of groups)
    if (/^[0-9a-f]{32}$/.test(session) && 'prompt_cache_key' in (group[0] as { body: object }).body)
      groups.set(
        session,
        JSON.parse(JSON.stringify(group).replaceAll(session, '<hex>')) as readonly unknown[],
      )
  return [...groups.values()]
    .map((group) => {
      const value = fix(group)
      return { text: JSON.stringify(value), value }
    })
    .sort((a, b) => {
      if (a.text < b.text) return -1
      return a.text > b.text ? 1 : 0
    })
    .map((group) => group.value)
}

/** A `wait` step's outcome, in the shape `tests/scenarios/scenarios.zig` writes. */
function outcome(request: Session.Request) {
  const result = request.result
  if (result?.ok)
    return {
      requestId: request.requestId,
      status: request.status,
      message: result.ok.message,
      model: result.ok.model,
      inputTokens: result.ok.usage.inputTokens,
      outputTokens: result.ok.usage.outputTokens,
      ...(result.ok.usage.costUsd === undefined ? {} : { costUsd: result.ok.usage.costUsd }),
      ...(result.ok.output === undefined ? {} : { output: result.ok.output }),
    }
  return {
    requestId: request.requestId,
    status: request.status,
    ...(result ? { error: result.error } : {}),
    ...(result?.steered ? { steered: true } : {}),
  }
}

const utf8 = new TextDecoder('utf-8', { fatal: true })

/** A log row as `eventRow` in `tests/scenarios/scenarios.zig` reads it. */
function eventRow(row: string) {
  const { at, ...event } = JSON.parse(row) as Event.Wire
  const age = Date.now() - (at ?? 0)
  if (age < 0 || age > 600_000) throw new Error(`The event was published ${age} ms ago: ${row}`)
  return event
}

/** A journal row as `journalRow` in `tests/scenarios/scenarios.zig` reads it. */
function journalRow(row: string) {
  const bytes = Buffer.from(row, 'base64')
  const payload = bytes.subarray(16)
  const fields: string[] = []
  let i = 0
  while (i + 4 <= payload.length) {
    const length = payload.readUInt32LE(i)
    const end = i + 4 + length
    const text = (() => {
      if (length === 0 || end > payload.length || payload.subarray(i + 4, end).includes(0)) return
      try {
        return utf8.decode(payload.subarray(i + 4, end))
      } catch {
        return undefined
      }
    })()
    if (text !== undefined) {
      // Control characters read as spaces, as the Zig runner writes them. A cell's snapshot
      // differs between the native and wasm engines, so it reads `<snapshot>` (`isSnapshot`).
      // A writer's tag hashes the mock's port, so it reads `<tag>` (`untagged`).
      const parts = text.split('\u0003').map((part, at) => {
        return at > 0 && part.length >= 16 ? `<tag>${part.slice(16)}` : part
      })
      const field = Array.from(parts.join(' '), (c) => (c.charCodeAt(0) < 0x20 ? ' ' : c)).join('')
      fields.push(field.length >= 256 && /^[A-Za-z0-9+/]+=*$/.test(field) ? '<snapshot>' : field)
      i = end
    } else i++
  }
  return { record: bytes.subarray(8, 16).toString('hex'), fields }
}

/**
 * Each error a step may end with, under the name of the Zig SDK's error for it. A
 * `Session.CommandError` is keyed with its code.
 */
const refusals: Readonly<Record<string, string>> = {
  'Session.ClosedError': 'Closed',
  'Session.CommandError conflict': 'Conflict',
  'Session.CommandError invalid-command': 'InvalidCommand',
  'Session.CommandError queue-full': 'QueueFull',
  'Session.CompactionError': 'CompactionFailed',
  'Session.InvalidOptionError provider': 'UnknownProvider',
  'Session.RequestNotFoundError': 'RequestNotFound',
}

/** The markers of `tests/scenarios/scenarios.zig`, each followed by a time or a random id. */
const markers = [
  'Chunk ID: ',
  'Wall time: ',
  'Wall time ',
  'running for ',
  'duration_ms":',
  'duration_ms\\":',
  'wall_us":',
  'wall_us\\":',
  '(ID: ',
  '/tasks/',
  '<task-id>',
  '/tmp/zeptos-',
  '"seed":',
  '"started_at":',
  '"now":',
  '"clock":',
  '"chunk_id":"',
  '"wall_time_seconds":',
  // A file time in nanoseconds, which a delegated command's landing sets. An older one is 0.
  'time\\":1',
  // A reply holds its request id, a random number of 15 or 16 digits.
  'remote frame of ',
]

/** The facts of `tests/scenarios/scenarios.zig`, each followed by a fact of the machine. */
const facts = ['OS Version: ', 'operating_system: ', 'Platform: ', 'Time zone: ', '<timezone>']

/**
 * `value` with `workdir` read as `<root>`, the date as `<date>`, the temporary directory as `/tmp`,
 * and `times` applied. The Zig runner opens its client without an environment, so its workspace
 * keeps task files under `/tmp`, and `os.tmpdir()` reads `TMPDIR`, which macOS sets to a
 * directory under `/var/folders`.
 */
function normalize(value: unknown, workdir: string): unknown {
  if (typeof value === 'string')
    return times(
      Replay.undated(Replay.spawnSessions(value))
        .replace(/^(\{"device_id":"","account_uuid":"","session_id":")[0-9a-f]{32}"}$/, '$1<hex>"}')
        .replaceAll(workdir, '<root>')
        .replaceAll(Os.tmpdir().replace(/\/$/, ''), '/tmp'),
    )
  if (Array.isArray(value)) return value.map((item) => normalize(item, workdir))
  if (value && typeof value === 'object')
    return Object.fromEntries(
      Object.entries(value).map((entry) => {
        const [key, item] = entry
        if (typeof item === 'string') {
          const child =
            (key === 'session' && ('node' in value || 'harness' in value)) ||
            (key === 'session_id' && ('kind' in value || ('agent_id' in value && 'mode' in value)))
          if (child && /^[0-9a-f]{32}$/.test(item)) return [key, '<hex>']
        }
        return [key, normalize(item, workdir)]
      }),
    )
  return value
}

/** `text` with the run after each marker read as `<n>`, and each UUID as `<uuid>`. */
function times(text: string): string {
  let out = ''
  let i = 0
  outer: while (i < text.length) {
    if (
      /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}/.test(text.slice(i, i + 36))
    ) {
      out += '<uuid>'
      i += 36
      continue
    }
    for (const fact of facts)
      if (text.startsWith(fact, i)) {
        out += fact
        i += fact.length
        const start = i
        while (i < text.length && !'\n\\<"'.includes(text[i]!)) i++
        if (i > start) out += '<fact>'
        continue outer
      }
    for (const marker of markers)
      if (text.startsWith(marker, i)) {
        out += marker
        i += marker.length
        const start = i
        // A clock run's readings are an array of pairs.
        const run = marker === '"clock":' ? /[0-9a-z.,[\]-]/ : /[0-9a-z.-]/
        while (i < text.length && run.test(text[i]!)) i++
        if (i > start) out += '<n>'
        continue outer
      }
    out += text[i]
    i++
  }
  return out
}
