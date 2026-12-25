/**
 * The zeptos playground's server: runs sessions on the zeptos package over the wasm engine,
 * on Claude or GPT through a subscription login or an API key, or on Ollama, and streams what
 * happens to the React page in `src/` over server-sent events. It signs in to the subscriptions as
 * `zeptos login` does. Every Claude and GPT session runs Code Mode, a GPT session runs its tools on a
 * hand (a local `HandServer` over stdio by default, or one the page names by URL). Root sessions
 * support GPT-Live or Gemini Live voice. Each Claude root owns a single SDK tree in SQLite.
 * The page lists its conversations and assignments together, with background agents read-only.
 *
 * Usage: `pnpm start` in this directory after `zig build` and `pnpm build:wasm`.
 * @module
 */
import * as Fs from 'node:fs'
import * as Http from 'node:http'
import * as Path from 'node:path'
import { DatabaseSync } from 'node:sqlite'
import { Client, type Event, type Plugin, Store, type Tree, Voice } from 'zeptos'
import { Client as LiteClient } from 'zeptos/lite'
import { Login } from 'zeptos/login'
import { codeMode, hand, workspace } from 'zeptos/plugins'
import { anthropic, ollama, openai } from 'zeptos/providers'
import { gemini, gptLive } from 'zeptos/voices'
import { heardOf } from './src/heard.ts'

const here = import.meta.dirname
const ts = Path.resolve(here, '../..')
const data = Path.resolve(process.env.ZEPTOS_UI_DATA ?? Path.join(here, '.data'))
const port = Number(process.env.PORT ?? 4477)
const ollamaUrl = process.env.OLLAMA_URL ?? 'http://localhost:11434'

/** One line the page receives over `/api/stream`, about a session (`run`). */
type Message = Record<string, unknown> & { kind: string }

const listeners = new Set<Http.ServerResponse>()
function broadcast(message: Message) {
  const line = `data: ${JSON.stringify(message)}\n\n`
  for (const response of listeners) response.write(line)
}

Fs.mkdirSync(data, { recursive: true })
const store = Store.sqlite(new DatabaseSync(Path.join(data, 'sessions.sqlite')))
// Import each legacy log in one transaction. A restart skips scopes that already committed.
const legacy = Path.join(data, 'store')
if (Fs.existsSync(legacy)) {
  for (const name of Fs.readdirSync(legacy)) {
    if (!name.endsWith('.jsonl')) continue
    const scope = decodeURIComponent(name.slice(0, -6))
    if ((await store.read(scope, 0, 1)).length) continue
    const rows = Fs.readFileSync(Path.join(legacy, name), 'utf8')
      .split('\n')
      .filter(Boolean)
      .map((line) => JSON.parse(line) as string)
    if (rows.length) await store.append(scope, 0, rows)
  }
}

/**
 * Who serves a session's model. Anthropic and OpenAI use the subscription login when one is saved,
 * and otherwise the API key in the environment. `ANTHROPIC_BASE_URL` and `OPENAI_BASE_URL` point
 * them elsewhere, such as at `zeptos-mock`.
 */
type Provider = 'anthropic' | 'ollama' | 'openai'

type Harness = 'claude' | 'codex' | 'generic'

/** What the page sends to open a session. */
type Config = {
  /**
   * Code Mode, on where the harness has it unless a session saved before it was the default turned
   * it off.
   */
  codeMode?: boolean | undefined
  /** Where tools run: a local hand by default, a hand at a URL, or this server's own workspace. */
  hand?: { kind: 'local' } | { kind: 'none' } | { kind: 'remote'; token: string; url: string }
  model: string
  provider: Provider
}

type Session = Awaited<ReturnType<ReturnType<typeof Client.create>['session']['create']>>

/** One session the page shows. */
type Run = {
  config: Config
  created: number
  id: string
  messages: Message[]
  client?: ReturnType<typeof Client.create> | undefined
  session?: Session | undefined
  /** Legacy foreground sessions have a parent but still own a separate SDK root. */
  node?: { background: boolean; id: number; root: string; closed: boolean }
  active?: string | undefined
  opening?: Promise<void> | undefined
  parent?: string | undefined
  fallbackTitle?: string | undefined
  status: 'closed' | 'open' | 'running'
  /** Haiku's name for the session, from its first prompt. */
  title?: string | undefined
  voice?: Voice.Voice | undefined
}

const runs = new Map<string, Run>()
const metaFile = Path.join(data, 'runs.json')
/** Root transcripts include voice and UI notices outside the SDK event log. */
const messagesDir = Path.join(data, 'messages')
Fs.mkdirSync(messagesDir, { recursive: true })

function saveMeta() {
  const saved = [...runs.values()].map((run) => {
    const display = { created: run.created, id: run.id, title: run.title }
    return run.node ? display : { ...display, config: run.config, parent: run.parent }
  })
  Fs.writeFileSync(`${metaFile}.tmp`, JSON.stringify(saved, null, 2))
  Fs.renameSync(`${metaFile}.tmp`, metaFile)
}

function push(run: Run, message: Message) {
  const full = { ...message, at: Date.now(), run: run.id }
  if (!run.node) {
    run.messages.push(full)
    Fs.appendFileSync(Path.join(messagesDir, `${run.id}.jsonl`), `${JSON.stringify(full)}\n`)
  }
  broadcast(full)
}

function setStatus(run: Run, status: Run['status']) {
  run.status = status
  push(run, { kind: 'status', status })
}

/** The harness each vendor's models are written for. */
function harnessOf(config: Config): Harness {
  if (config.provider === 'anthropic') return 'claude'
  if (config.provider === 'openai') return 'codex'
  return 'generic'
}

/** Whether the session runs Code Mode: always on the claude and codex harnesses. */
function codeModeOn(config: Config) {
  const harness = harnessOf(config)
  return config.codeMode !== false && (harness === 'claude' || harness === 'codex')
}

/**
 * Where the session's tools run. The hand plugin needs the codex harness, so others use the
 * workspace.
 */
function handOf(config: Config): NonNullable<Config['hand']> {
  return harnessOf(config) === 'codex' ? (config.hand ?? { kind: 'local' }) : { kind: 'none' }
}

/** How deep the agent tree goes: agents need the claude harness, in Code Mode or direct. */
function depthOf(config: Config) {
  return harnessOf(config) === 'claude' ? 255 : 0
}

/** The workspace root includes legacy chats that own separate SDK sessions. */
function rootOf(run: Run) {
  let root = run
  // A chain is at most as long as the list of runs, so the walk ends even on a corrupt meta file.
  for (let step = 0; step < runs.size && root.parent && runs.has(root.parent); step++)
    root = runs.get(root.parent)!
  return root
}

/** The session's directory, which the sessions its agents start share, so they see its files. */
function workspaceOf(run: Run) {
  const dir = Path.join(data, 'workspaces', rootOf(run).id)
  Fs.mkdirSync(dir, { recursive: true })
  return dir
}

/**
 * The tool host: a hand, by default `examples/hand-server.ts` on stdio in the session's workspace.
 */
function toolsOf(run: Run) {
  const root = workspaceOf(run)
  const target = handOf(run.config)
  if (target.kind === 'none') return watched(run, workspace({ root }))
  if (target.kind === 'remote')
    return watched(run, hand({ root, token: target.token, url: target.url }))
  const server =
    `${process.execPath} --import ${Path.join(ts, 'scripts/internal/resolve.ts')} ` +
    `${Path.join(ts, 'examples/hand-server.ts')}`
  return watched(run, hand({ command: `cd '${root}' && exec ${server}`, root }))
}

/**
 * Reports each command the brain's sandbox delegates (`sh.command`) as a `delegate` message, once
 * when it starts and once when its reply comes back, so the page shows the hand's work inside the
 * cell. The sandbox lands the reply's changes after `run` returns, and the cell's output reports a
 * conflict.
 */
function watched<plugin extends Plugin.Plugin>(run: Run, plugin: plugin): plugin {
  const config = plugin.config
  if (!config) return plugin
  return {
    ...plugin,
    async config(context) {
      const configured = await config(context)
      const inner = configured.workspace
      if (!inner) return configured
      return {
        ...configured,
        workspace: {
          ...inner,
          async run(call) {
            if (call.name !== 'sh.command') return inner.run(call)
            const input = JSON.parse(call.input) as { argv?: readonly string[]; cwd?: string }
            const started = Date.now()
            const line = {
              argv: input.argv ?? [],
              callId: call.callId,
              cwd: input.cwd ?? '',
              kind: 'delegate',
              startedAt: started,
              target: handOf(run.config).kind === 'none' ? 'workspace' : 'hand',
            } as const
            push(run, line)
            const result = await inner.run(call).catch((error: unknown) => {
              push(run, { ...line, endedAt: Date.now(), error: String(error) })
              throw error
            })
            push(run, { ...line, endedAt: Date.now(), ...replyOf(result) })
            return result
          },
        },
      }
    },
  }
}

/** What the page shows of a delegated command's reply: its exit status and the paths it changed. */
function replyOf(result: { error: boolean; text: string }) {
  if (result.error) return { error: result.text }
  try {
    type Reply = {
      changes?: { deleted?: readonly string[]; files?: readonly { path: string }[] }
      status?: number
    }
    const reply = JSON.parse(result.text) as Reply
    const files = (reply.changes?.files ?? []).map((file) => file.path)
    return { changed: [...files, ...(reply.changes?.deleted ?? [])], exit: reply.status ?? 0 }
  } catch {
    return { error: result.text }
  }
}

const anthropicKey = () => process.env.ANTHROPIC_API_KEY || process.env.ZEPTOS_ANTHROPIC_API_KEY
const openaiKey = () => process.env.OPENAI_API_KEY || process.env.ZEPTOS_OPENAI_API_KEY
const geminiKey = () => process.env.GEMINI_API_KEY || process.env.ZEPTOS_GEMINI_API_KEY

/** The voice vendors the page can pick. */
type Vendor = 'gemini' | 'gpt-live'

/** Whether a subscription login is saved for the issuer. */
const signedIn = (issuer: Login.Issuer) =>
  Login.create({ issuer })
    .read()
    .then(
      (saved) => saved !== undefined,
      () => false,
    )

/** Who serves `provider`: the subscription login when one is saved, and otherwise the API key. */
async function providerOf(provider: Provider) {
  const anthropicUrl = process.env.ANTHROPIC_BASE_URL
  const openaiUrl = process.env.OPENAI_BASE_URL
  return await (async () => {
    if (provider === 'anthropic')
      return anthropic({
        ...((await signedIn('claude'))
          ? { plan: Login.create({ issuer: 'claude' }).plan }
          : { apiKey: anthropicKey() }),
        ...(anthropicUrl ? { baseUrl: anthropicUrl } : {}),
      })
    if (provider === 'openai')
      return openai({
        ...((await signedIn('chatgpt'))
          ? { plan: Login.create({ issuer: 'chatgpt' }).plan }
          : { apiKey: openaiKey() }),
        ...(openaiUrl ? { baseUrl: openaiUrl } : {}),
      })
    return ollama({ baseUrl: `${ollamaUrl}/v1` })
  })()
}

/**
 * Names a run with Claude Haiku from its first prompt, on the Claude login or key. Without either,
 * or when the call fails, the page keeps the first prompt as the title. The lite client gives the
 * one-off session no tools, and the claude harness sends the system prompt a Claude login needs.
 */
async function nameRun(run: Run, prompt: string) {
  if (!(await signedIn('claude')) && !anthropicKey()) return
  const client = LiteClient.create({
    providers: [await providerOf('anthropic')],
    store: Store.memory(),
  })
  const session = await client.session.create({ harness: 'claude', model: 'claude-haiku-5-5' })
  try {
    const finished = await session.wait(
      await session.send({
        prompt:
          `Write a title of at most six words for a conversation that starts with the ` +
          `message below. Reply with the title only, with no quotes or punctuation at the ` +
          `end.\n\n<message>\n${prompt}\n</message>`,
      }),
    )
    const title = finished.result?.ok?.message
      ?.trim()
      .split('\n')[0]
      ?.replace(/^["'*#\s]+|["'.*\s]+$/g, '')
      .slice(0, 80)
    if (!title) return
    run.title = title
    saveMeta()
    broadcast({ kind: 'status', run: run.id, status: run.status })
  } catch {
    // The first prompt stays the title.
  } finally {
    await session.dispose()
  }
}

/** Only roots need launch settings. Older sidebar entries also copied the SDK node. */
type SavedRun = {
  config?: Config
  created: number
  id: string
  node?: unknown
  parent?: string
  title?: string
}

/** The columns the sidebar reads from the tree journal in src/tree/tree.zig. */
type TreeRow = {
  create_id?: string
  foreground?: boolean
  model: string
  node: number
  parent: number
  role?: string
  session: string
  status: Tree.Status
  task: string
}

/** The snapshot lists parents before children. Reading it never takes the root lease. */
async function restoreTree(root: Run, display: ReadonlyMap<string, SavedRun>) {
  const { rows } = await store.treeSnapshot!(`tree/${root.id}`)
  const ids = [root.id]
  for (const row of rows) {
    const entry = JSON.parse(row) as TreeRow
    const parent = ids[entry.parent]
    if (!parent || entry.node !== ids.length || runs.has(entry.session))
      throw new Error('Invalid playground tree.')
    ids.push(entry.session)
    const saved = display.get(entry.session)
    const config = { ...root.config, model: entry.model }
    const child = createRun(config, entry.session, saved?.created ?? root.created)
    child.parent = parent
    const foreground = entry.foreground ?? !!entry.create_id
    child.fallbackTitle =
      (entry.foreground === undefined && entry.create_id && entry.role) ||
      withoutFiles(entry.task)?.slice(0, 80)
    child.title = saved?.title
    const closed = childStatus(entry.status) === 'closed'
    child.node = { background: !foreground, closed, id: entry.node, root: root.id }
    child.status = closed ? 'closed' : 'open'
  }
}

/** Node numbers belong to one SDK root. Only session IDs identify chats across trees. */
function syncTree(root: Run) {
  const nodes = root.session!.tree().nodes
  let changed = false
  for (const node of nodes) {
    if (!node.id) continue
    const status = childStatus(node.status)
    const closed = status === 'closed'
    const child = runs.get(node.sessionId) ?? createRun(root.config, node.sessionId)
    if (!child.node) {
      child.node = { background: node.mode === 'background', closed, id: node.id, root: root.id }
      child.parent = nodes[node.parentId!]!.sessionId
      child.fallbackTitle = withoutFiles(node.prompt)?.slice(0, 80)
      changed = true
    } else {
      child.node.background = node.mode === 'background'
      child.node.closed = closed
    }
    // A host message can run after the original assignment reaches a terminal state.
    const next = child.active && !closed ? 'running' : status
    if (child.status !== next) setStatus(child, next)
  }
  if (changed) saveMeta()
  return nodes
}

function childStatus(status: Tree.Status): Run['status'] {
  if (status === 'closed' || status === 'closing') return 'closed'
  return status === 'running' || status === 'pending' ? 'running' : 'open'
}

async function conversation(parent: Run, requestId: string) {
  if (parent.node?.closed) throw new Error('This agent is closed.')
  const root = parent.node ? must(parent.node.root) : parent
  const session = await ready(root)
  const node = await session.child.create({
    completion: 'host',
    mode: 'foreground',
    parentId: parent.node?.id ?? 0,
    requestId,
  })
  syncTree(root)
  return must(node.sessionId)
}

/** Recovery can emit before listeners attach. Read committed pages without opening a writer. */
async function* history(run: Run) {
  let after = 0
  for (;;) {
    const page = await Store.history(store, { after, limit: 500, sessionId: run.id })
    yield* page.events
    if (!page.hasMore) break
    after = page.next
  }
}

function watchChildren(run: Run, session: Session) {
  let nodes = syncTree(run)
  // A foreground spawn without a prompt emits no child events. Check its caller's results too.
  session.on('events', (events) => {
    if (events.some((event) => event.type === 'tool.result')) nodes = syncTree(run)
  })
  session.on('child', (batch) => {
    if (!nodes[batch.id] || batch.events.some((event) => event.type === 'tool.result'))
      nodes = syncTree(run)
    const child = must(nodes[batch.id]!.sessionId)
    for (const event of batch.events) {
      if (event.type === 'run.started') {
        child.active = event.requestId
        if (child.status !== 'running') setStatus(child, 'running')
      }
      push(child, { event, kind: 'event' })
      if (event.type === 'run.completed' || event.type === 'run.failed') {
        child.active = undefined
        nodes = syncTree(run)
      }
    }
  })
}

/** Opens the run's session: a new one, or the one its id names in the store. */
async function openRun(run: Run) {
  const config = run.config
  const provider = await providerOf(config.provider)
  const depth = depthOf(config)
  const client = Client.create({
    parallelTools: true,
    permissionMode: 'bypass',
    plugins: [toolsOf(run), ...(codeModeOn(config) ? [codeMode()] : [])],
    providers: [provider],
    store,
  })
  const session = await client.session.create({
    harness: harnessOf(config),
    id: run.id,
    maxDepth: depth,
    model: config.model,
    // Code Mode is the SDK's default, so a session with it off asks for direct calls.
    orchestration: codeModeOn(config) ? 'code-mode' : 'direct',
  })
  session.on('events', (events) => {
    for (const event of events) {
      push(run, { event, kind: 'event' })
      if (event.type === 'run.started' && run.status !== 'running') setStatus(run, 'running')
    }
  })
  session.on('request', (request) => {
    push(run, { kind: 'request', request })
    if (request.result && run.status === 'running') setStatus(run, 'open')
    if (depth) syncTree(run)
  })
  run.client = client
  run.session = session
  if (depth) watchChildren(run, session)
  const seen = new Set(
    run.messages.flatMap((line) =>
      line.kind === 'event' ? [(line.event as Event.Event).seq] : [],
    ),
  )
  for await (const event of history(run)) {
    if (!seen.has(event.seq)) push(run, { event, kind: 'event' })
  }
  if (run.status === 'closed') setStatus(run, 'open')
}

async function closeRun(run: Run) {
  endVoice(run)
  const client = run.client
  // Disposing the client closes its sessions and the hand it started.
  if (client) await client.dispose().catch(() => undefined)
  run.client = undefined
  run.session = undefined
  if (run.status !== 'closed') setStatus(run, 'closed')
}

/** Simultaneous child messages after restart share the same lease acquisition. */
async function ready(run: Run) {
  const root = run.node ? must(run.node.root) : run
  if (!root.session) {
    root.opening ??= openRun(root).finally(() => {
      root.opening = undefined
    })
    await root.opening
  }
  return root.session!
}

/**
 * Puts a voice in front of the run's session, whatever provider the run's agent uses, and opens
 * its vendor's session with the server's key. GPT-Live trades the page's SDP offer for an answer.
 * Gemini mints a one-use ephemeral token, and the page opens Gemini's WebSocket with the URL and
 * sends the setup first, so the key never reaches the page. The page relays what the vendor sends
 * through `/voice/event` and sends each `voice-send` line back.
 */
async function startVoice(run: Run, input: { sdp: string; vendor: Vendor }) {
  if (run.node) throw new Error('Voice requires a root session.')
  const session = await ready(run)
  endVoice(run)
  const voice: Voice.Voice =
    input.vendor === 'gemini'
      ? await Voice.create(session, {
          provider: gemini({ apiKey: geminiKey(), baseUrl: process.env.GEMINI_BASE_URL }),
          voice: 'Kore',
        })
      : // Without a key or base URL, GPT-Live falls back to the run's `openai` provider.
        await Voice.create(session, {
          provider: gptLive({ apiKey: openaiKey(), baseUrl: process.env.OPENAI_BASE_URL }),
          voice: 'marin',
        })
  const report = (line: Record<string, unknown>) => push(run, { kind: 'voice', voice: line })
  voice.on('send', (event) => broadcast({ event, kind: 'voice-send', voice: run.id }))
  voice.on('delegated', (delegation) => report({ type: 'delegated', ...delegation }))
  voice.on('routed', (routed) => report({ type: 'routed', ...routed }))
  voice.on('liveError', (error) =>
    report({ text: error.code ? `${error.code}: ${error.message}` : error.message, type: 'error' }),
  )
  voice.on('ended', (ending) => {
    if (run.voice === voice) run.voice = undefined
    report({ reason: ending.reason, type: 'ended' })
  })
  const connected = (
    voice.provider.id === 'gemini' ? voice.connect() : voice.connect({ sdp: input.sdp })
  ).catch((error: unknown) => {
    voice.removeAllListeners('ended')
    endVoiceOf(voice)
    throw error
  })
  const answer = await connected
  run.voice = voice
  return answer
}

/**
 * Ends a voice at once: the first close asks GPT-Live to end, and the second does not wait. A
 * Gemini voice ends at the first.
 */
function endVoiceOf(voice: Voice.Voice) {
  // The second close ends the voice at once, so the first's promise needs no wait.
  void voice.close()
  void voice.close()
}

function endVoice(run: Run) {
  if (run.voice) endVoiceOf(run.voice)
}

/** What this machine can run: credentials present (never their values), logins, and Ollama. */
async function info() {
  const models = await fetch(`${ollamaUrl}/api/tags`, { signal: AbortSignal.timeout(800) }).then(
    async (response) =>
      ((await response.json()) as { models: readonly { name: string }[] }).models.map(
        (model) => model.name,
      ),
    () => undefined,
  )
  const [claudeLogin, chatgptLogin] = await Promise.all([signedIn('claude'), signedIn('chatgpt')])
  return {
    credentials: {
      anthropic: Boolean(anthropicKey()),
      chatgptLogin,
      claudeLogin,
      gemini: Boolean(geminiKey()),
      openai: Boolean(openaiKey()),
    },
    ollama: models,
  }
}

/** A sign-in the page started and has not finished: how to hand it the pasted text. */
type Pending = { cancel(): Promise<void>; done: Promise<void>; finish(text: string): Promise<void> }
const pending = new Map<Login.Issuer, Pending>()

/**
 * Starts a subscription sign-in and returns the issuer's authorization URL for the page to open.
 * Claude shows a `code#state` text after the person authorizes, which the page pastes back. ChatGPT
 * redirects to a listener on this server's localhost, which finishes by itself when the browser
 * runs here, and otherwise from the redirect address the page pastes, which the server then
 * requests.
 */
async function startLogin(issuer: Login.Issuer) {
  await pending.get(issuer)?.cancel()
  const login = Login.create({ issuer })
  let code: ((text: string) => void) | undefined
  const url = new Promise<string>((resolve, reject) => {
    const done = login.signIn({
      open: (address) => resolve(address),
      ...(issuer === 'claude' ? { code: () => new Promise<string>((give) => (code = give)) } : {}),
    })
    done.catch(reject)
    const listener = async () => new URL(new URL(await url).searchParams.get('redirect_uri') ?? '')
    const entry: Pending = {
      // A wrong code or a callback without one ends the sign-in and frees its listener's port.
      async cancel() {
        if (issuer === 'claude') code?.('#')
        else {
          const at = await listener()
          await fetch(`${at.origin}${at.pathname}?error=cancelled`).catch(() => undefined)
        }
        await done.catch(() => undefined)
      },
      done,
      async finish(text) {
        if (issuer === 'claude') code?.(text)
        else {
          // Only the listener's own callback is requested, so the page cannot point the server
          // elsewhere.
          const callback = new URL(text || 'http://localhost/')
          const at = await listener()
          if (callback.origin !== at.origin || callback.pathname !== at.pathname)
            throw new Error('Paste the address the sign-in tab ended on.')
          await fetch(callback).catch(() => undefined)
        }
        await done
      },
    }
    pending.set(issuer, entry)
    void done.then(
      () => pending.get(issuer) === entry && pending.delete(issuer),
      () => pending.get(issuer) === entry && pending.delete(issuer),
    )
  })
  return { url: await url }
}

function issuerOf(name: string | undefined): Login.Issuer {
  if (name === 'claude' || name === 'chatgpt') return name
  throw new Error(`No sign-in for ${name}.`)
}

/** A run as the page lists it, titled by Haiku, or by its first prompt until Haiku answers. */
function summary(run: Run) {
  const first = run.messages.find((message) => message.kind === 'prompt')?.text as
    | string
    | undefined
  return {
    codeMode: codeModeOn(run.config),
    config: run.config,
    created: run.created,
    depth: depthOf(run.config),
    hand: handOf(run.config).kind,
    harness: harnessOf(run.config),
    id: run.id,
    node: run.node,
    parent: run.parent,
    status: run.status,
    title:
      run.title ??
      run.fallbackTitle ??
      (run.node ? `Agent ${run.node.id}` : first && withoutFiles(first)),
  }
}

/** A prompt without its `<attachment>` blocks, or undefined when nothing else is left. */
function withoutFiles(prompt: string) {
  return (
    prompt.replace(/\n*<attachment name="[^"]*">[\s\S]*?<\/attachment>/g, '').trim() || undefined
  )
}

async function body(request: Http.IncomingMessage) {
  const chunks: Buffer[] = []
  for await (const chunk of request) chunks.push(chunk as Buffer)
  return chunks.length
    ? (JSON.parse(Buffer.concat(chunks).toString()) as Record<string, unknown>)
    : {}
}

function must(id: string | undefined) {
  const run = runs.get(id ?? '')
  if (!run) throw new Error(`No session ${id}.`)
  return run
}

/**
 * Sends a prompt to a run as its user, opening the run first, and names the run from its first
 * prompt. `steer` starts a request when the session is idle and joins the running one otherwise.
 */
async function send(run: Run, options: { prompt: string; steer: boolean }) {
  const prompt = options.prompt
  const steer = options.steer
  if (run.node) {
    if (run.node.closed || run.node.background) throw new Error('This agent is read-only.')
    const session = await ready(run)
    await session.child.send({ id: run.node.id, prompt, steer })
    if (!run.title && !run.fallbackTitle) {
      run.title = withoutFiles(prompt)?.slice(0, 80)
      saveMeta()
    }
    return
  }
  const named = run.title || run.messages.some((message) => message.kind === 'prompt')
  push(run, { kind: 'prompt', steer, text: prompt })
  if (!named && withoutFiles(prompt)) void nameRun(run, withoutFiles(prompt)!)
  // The run reads as running from the moment it takes the prompt, not from the engine's
  // `run.started`, which waits for the session to open and the request to start.
  const idle = run.status !== 'running'
  if (idle) setStatus(run, 'running')
  const failed = (error: Error) => {
    push(run, { kind: 'log', level: 'error', text: error.message })
    if (idle && run.status === 'running') setStatus(run, 'open')
  }
  const session = await ready(run).catch((error: Error) => {
    failed(error)
    throw error
  })
  void session.send({ prompt, steer }).catch(failed)
}

function createRun(config: Config, id: string = crypto.randomUUID(), created = Date.now()) {
  const run: Run = { config, created, id, messages: [], status: 'closed' }
  runs.set(id, run)
  return run
}

/** A route's handler: the path's parameters in order, and the request's JSON body. */
type Route = (params: readonly string[], input: Record<string, unknown>) => unknown

const routes: Record<string, Route> = {
  'GET /api/info': () => info(),
  'POST /api/login/:issuer': (params) => startLogin(issuerOf(params[0])),
  'POST /api/login/:issuer/finish': async (params, input) => {
    const entry = pending.get(issuerOf(params[0]))
    if (!entry) throw new Error('Start the sign-in again.')
    await entry.finish(String(input.text ?? ''))
    return info()
  },
  'POST /api/login/:issuer/out': async (params) => {
    await Login.create({ issuer: issuerOf(params[0]) }).signOut()
    return info()
  },
  'GET /api/runs': () => [...runs.values()].map(summary).sort((a, b) => b.created - a.created),
  'GET /api/runs/:id': async (params) => {
    const run = must(params[0])
    if (!run.node) return { ...summary(run), messages: run.messages }
    const messages = await Array.fromAsync(history(run), (event) => ({
      at: run.created,
      event,
      kind: 'event',
      run: run.id,
    }))
    return { ...summary(run), messages }
  },
  'POST /api/runs/:id/children': async (params, input) => {
    const parent = must(params[0])
    if (parent.node?.background || !depthOf(parent.config)) throw new Error('No active tree.')
    return summary(await conversation(parent, String(input.requestId ?? '')))
  },
  'POST /api/runs/:id/retain': async (params) => {
    const run = must(params[0])
    if (!run.node || run.node.closed) throw new Error('Select an open subagent.')
    await (await ready(run)).child.retain({ id: run.node.id })
    run.node.background = false
    setStatus(run, run.status)
    return summary(run)
  },
  'POST /api/runs': async (_params, input) => {
    const run = createRun(input as unknown as Config)
    saveMeta()
    await ready(run)
    return summary(run)
  },
  'POST /api/runs/:id/send': async (params, input) => {
    await send(must(params[0]), {
      prompt: String(input.prompt ?? ''),
      steer: input.steer !== false,
    })
    return { ok: true }
  },
  'POST /api/runs/:id/cancel': async (params) => {
    const run = must(params[0])
    if (!run.node) return run.session?.cancel()
    if (!run.active || run.node.background) throw new Error('No active conversation.')
    return (await ready(run)).child.cancel({ id: run.node.id, requestId: run.active })
  },
  // Later requests run on the new model, which `Session.settings` saves with the session.
  'POST /api/runs/:id/model': async (params, input) => {
    const run = must(params[0])
    if (run.node) throw new Error('A child keeps its initial model.')
    const model = String(input.model ?? '').trim()
    if (!model) throw new Error('Name a model.')
    await (await ready(run)).settings({ model })
    run.config = { ...run.config, model }
    saveMeta()
    push(run, { kind: 'log', text: `Model: ${model}` })
    return summary(run)
  },
  'POST /api/runs/:id/voice': (params, input) =>
    startVoice(must(params[0]), {
      sdp: String(input.sdp ?? ''),
      vendor: input.vendor === 'gemini' ? 'gemini' : 'gpt-live',
    }),
  'POST /api/runs/:id/voice/event': (params, input) => {
    const run = must(params[0])
    const voice = run.voice
    if (!voice) throw new Error('The session has no voice.')
    const times = (input.times ?? []) as readonly number[]
    for (const [index, event] of (input.events as readonly string[]).entries()) {
      // The transcript shows in the chat as it is heard, whether or not the voice hands it on.
      const heard = heardOf(event, times[index] ?? 0)
      // The voice hears nothing before its session starts, so the chat says Voice on only then.
      if (heard.started) push(run, { kind: 'voice', voice: { type: 'started' } })
      for (const line of heard.lines) push(run, { kind: 'voice', voice: line })
      voice.receive(event)
    }
    return { ok: true }
  },
  'POST /api/runs/:id/voice/disconnected': (params, input) => {
    must(params[0]).voice?.disconnected({ reason: String(input.reason ?? 'disconnected') })
    return { ok: true }
  },
  'POST /api/runs/:id/voice/close': (params) => {
    must(params[0]).voice?.close()
    return { ok: true }
  },
}

const server = Http.createServer(async (request, response) => {
  const url = new URL(request.url ?? '/', 'http://localhost')
  if (!url.pathname.startsWith('/api/')) {
    const dist = Path.join(here, 'dist')
    const file = Path.join(dist, url.pathname === '/' ? 'index.html' : url.pathname)
    const found = file.startsWith(dist) && Fs.existsSync(file) && Fs.statSync(file).isFile()
    const served = found ? file : Path.join(dist, 'index.html')
    if (!Fs.existsSync(served)) {
      response.writeHead(404).end('Run `pnpm build` first, or `pnpm dev` for the dev server.')
      return
    }
    const types: Record<string, string> = {
      '.css': 'text/css',
      '.html': 'text/html; charset=utf-8',
      '.js': 'text/javascript',
      '.svg': 'image/svg+xml',
    }
    response.writeHead(200, {
      'content-type': types[Path.extname(served)] ?? 'application/octet-stream',
    })
    response.end(Fs.readFileSync(served))
    return
  }
  if (url.pathname === '/api/stream') {
    response.writeHead(200, {
      'cache-control': 'no-cache',
      connection: 'keep-alive',
      'content-type': 'text/event-stream',
    })
    response.write(': open\n\n')
    listeners.add(response)
    const ping = setInterval(() => response.write(': ping\n\n'), 15_000)
    request.on('close', () => {
      clearInterval(ping)
      listeners.delete(response)
    })
    return
  }
  const segments = url.pathname.split('/')
  for (const [key, handler] of Object.entries(routes)) {
    const [method, pattern] = key.split(' ')
    const parts = pattern!.split('/')
    if (method !== request.method || parts.length !== segments.length) continue
    const params: string[] = []
    if (
      !parts.every((part, i) =>
        part.startsWith(':')
          ? params.push(decodeURIComponent(segments[i]!)) > 0
          : part === segments[i],
      )
    )
      continue
    try {
      const result = await handler(params, await body(request))
      response.writeHead(200, { 'content-type': 'application/json' })
      response.end(JSON.stringify(result ?? null))
    } catch (error) {
      response.writeHead(400, { 'content-type': 'application/json' })
      response.end(
        JSON.stringify({ error: error instanceof Error ? error.message : String(error) }),
      )
    }
    return
  }
  response.writeHead(404).end()
})

// Sessions saved by an earlier server come back closed, and reopen from the store on the next
// message.
if (Fs.existsSync(metaFile)) {
  const entries = JSON.parse(Fs.readFileSync(metaFile, 'utf8')) as readonly SavedRun[]
  const display = new Map(entries.map((entry) => [entry.id, entry]))
  for (const saved of entries) {
    if (saved.node || !saved.config) continue
    // Sessions from before the providers merged name their login, and recordings are gone.
    const provider = { 'chatgpt-login': 'openai', 'claude-login': 'anthropic' }[
      saved.config.provider as string
    ] as Provider | undefined
    const config = { ...saved.config, provider: provider ?? saved.config.provider }
    if (!['anthropic', 'ollama', 'openai'].includes(config.provider)) continue
    const run = createRun(config, saved.id, saved.created)
    run.parent = saved.parent
    run.title = saved.title
    if (depthOf(config)) await restoreTree(run, display)
    const file = Path.join(messagesDir, `${saved.id}.jsonl`)
    if (Fs.existsSync(file))
      for (const line of Fs.readFileSync(file, 'utf8').split('\n').filter(Boolean))
        run.messages.push(JSON.parse(line) as Message)
  }
  if (entries.some((entry) => entry.node)) saveMeta()
}

const shutdown = async () => {
  for (const run of runs.values()) await closeRun(run)
  process.exit(0)
}
process.on('SIGINT', () => void shutdown())
process.on('SIGTERM', () => void shutdown())

server.listen(port, process.env.HOST ?? '127.0.0.1', () =>
  process.stdout.write(`zeptos playground at http://${process.env.HOST ?? '127.0.0.1'}:${port}\n`),
)
