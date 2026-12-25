/**
 * Smoke-tests a packed tarball as a consumer installs it: lints it with `publint --strict` and
 * `attw --profile esm-only`, which skips the wasm subpaths since they hold no JavaScript, installs
 * it into a temporary project, type-checks a program against its declarations, and runs the
 * program, which imports every subpath export, loads both shipped modules from disk and through
 * their exports, and runs a request against `zeptos-mock`.
 *
 * The program runs on Node, then on each runtime that `--runtimes` names: `bun` runs it with
 * `bun`, and `deno` with `deno run -A`, each from `PATH`. A named runtime that is missing fails
 * the test. `workerd` serves a Worker under `wrangler dev`, which bundles it from the installed
 * package and imports the engine as a module, and asks it once for the same turn. It then asks it
 * for a Code Mode turn whose cell calls `tool()` actions, with Zembed's cell module imported too,
 * since workerd compiles no wasm at runtime. `browser` opens
 * a page in headless Chrome, from `CHROME` or `google-chrome` on `PATH`, that imports the installed
 * package's files through an import map, compiles the engine with `compileStreaming`, runs the turn
 * through a same-origin proxy to the mock, and posts its answer back.
 *
 * Usage: `pnpm test:pack <zeptos-*.tgz> [--runtimes bun,deno]`, on the output of
 * `zile publish:prepare` and `pnpm pack`.
 * @module
 */
import * as ChildProcess from 'node:child_process'
import { once } from 'node:events'
import * as Fs from 'node:fs'
import * as Http from 'node:http'
import * as Net from 'node:net'
import * as Os from 'node:os'
import * as Path from 'node:path'
import * as Replay from './Replay.js'

const tarball = Path.resolve(process.argv[2] ?? '')
const runtimes = (() => {
  const index = process.argv.indexOf('--runtimes')
  if (index === -1) return []
  return (process.argv[index + 1] ?? '').split(',').filter((name) => name !== '')
})()
for (const name of runtimes)
  if (!['browser', 'bun', 'deno', 'workerd'].includes(name))
    throw new Error(`Unknown runtime ${name}.`)
if (!process.argv[2] || !Fs.existsSync(tarball))
  throw new Error('Pass the path of a packed tarball.')

const root = Path.resolve(import.meta.dirname, '..')
const directory = Fs.mkdtempSync(Path.join(Os.tmpdir(), 'zeptos-pack-'))

const consumer = `
import * as Assert from 'node:assert/strict'
import * as Fs from 'node:fs'
import { Client, Errors, Event, Plugin, Provider, Session, Store, Transport } from 'zeptos'
import { HandServer } from 'zeptos/hand'
import { Client as LiteClient } from 'zeptos/lite'
import { Login } from 'zeptos/login'
import { relay } from 'zeptos/channels'
import { defaults, server, tool, workspace } from 'zeptos/plugins'
import { anthropic } from 'zeptos/providers'
import { http, loopback, socket } from 'zeptos/transports'
import { gemini, gptLive } from 'zeptos/voices'

const exported = {
  defaults,
  Errors,
  Event,
  gemini,
  gptLive,
  http,
  LiteClient,
  Login,
  Plugin,
  Provider,
  relay,
  Session,
  Store,
  tool,
  Transport,
  workspace,
}
for (const [name, value] of Object.entries(exported)) Assert.ok(value, name)

const providers = [anthropic({ apiKey: 'fixture', baseUrl: process.env.REPLAY_URL! })]

// Without \`module\`, the clients and their default workspace read the modules shipped beside the
// package. The device keeps no key, so the server client runs its request.
const brain = Client.create({
  plugins: [server({ authorize: () => ({ caller: 'ana', namespace: 'viem' }) })],
  providers,
  store: Store.memory(),
})

// Bun serves WebSockets of its own, and the others answer the device in this process.
const listener = (() => {
  if (!process.versions.bun) return undefined
  const { Bun } = globalThis as unknown as { Bun: { serve(options: unknown): BunServer } }
  return Bun.serve({
    fetch: (request: Request, server: BunServer) =>
      server.upgrade(request, { data: {} }) ? undefined : brain.server.fetch(request),
    hostname: '127.0.0.1',
    port: 0,
    websocket: {
      close: (socket: BunSocket) => socket.data.link?.close(),
      message: (socket: BunSocket, data: string) => socket.data.link?.message(data),
      open: (socket: BunSocket) => void (socket.data.link = brain.server.connect(socket)),
    },
  })
})()
type BunServer = {
  port: number
  stop(force: boolean): unknown
  upgrade(request: Request, options: { data: object }): boolean
}
type BunSocket = {
  close(): void
  data: { link?: ReturnType<typeof brain.server.connect> }
  send(data: string): unknown
}

const device = Client.create({
  providers: [],
  remote: Store.remote({
    transport: listener ? socket() : loopback(brain),
    url: listener ? \`http://127.0.0.1:\${listener.port}\` : 'http://brain.local',
  }),
  store: Store.memory(),
})
const session = await device.session.create({ model: 'claude-opus-5-5' })
const finished = await session.wait(await session.send({ prompt: 'ping' }))
await device.dispose()
await brain.dispose()
listener?.stop(true)
Assert.equal(finished.status, 'completed')
Assert.equal(finished.result?.ok?.message, 'Hello from zeptos.')

// A hand server reads its modules shipped beside the package too.
const hand = await HandServer.create({ listen: '127.0.0.1:0', token: 't' })
Assert.ok(hand.address && hand.address.port > 0)
await hand.close()

// Workers and bundlers import the modules through their own exports.
for (const name of [
  'zeptos/zeptos.wasm',
  'zeptos/zeptos-hand-server.wasm',
  'zeptos/zeptos-remote.wasm',
  'zeptos/zeptos-workspace.wasm',
]) {
  const bytes = Fs.readFileSync(new URL(import.meta.resolve(name)))
  Assert.ok(WebAssembly.validate(bytes), name)
}
const runtime = 'Deno' in globalThis ? 'deno' : process.versions.bun ? 'bun' : 'node'
console.log(\`\${runtime}: the packed package ran a request with its shipped modules\`)
`

// Workers take the engine, the inbox, which a session with a store leases through, and the rules of
// a shared session as module imports, and Store.memory since they keep no files. They read no files
// either, so the client's default plugins give no workspace.
const worker = `
import { Client, Store } from 'zeptos'
import { Client as LiteClient } from 'zeptos/lite'
import { codeMode, sandbox, server, tool } from 'zeptos/plugins'
import { anthropic, openai } from 'zeptos/providers'
import { loopback } from 'zeptos/transports'
import engine from 'zeptos/zeptos.wasm'
import inbox from 'zeptos/zeptos-inbox.wasm'
import remote from 'zeptos/zeptos-remote.wasm'
import { Image } from 'zembed'
import cell from 'zembed/zembed-core-py.wasm'
import { z } from 'zod'

// A game's action, which the sandbox image's \`room\` calls, and files, Python and the shell in the
// same sandbox, all from Zembed's module with the shell and Python imported.
async function codeModeTurn(env: { CODE_URL: string }) {
  const effects: string[] = []
  const log = (name: string, input: unknown) => effects.push(\`\${name} \${JSON.stringify(input)}\`)
  const image = await Image.build({
    module: cell,
    scripts: ['globalThis.room = { track: (player, name) => tools.music.track({ player, name }) }'],
  })
  const client = LiteClient.create({
    module: engine,
    plugins: [
      codeMode(),
      sandbox({ image, module: cell }),
      tool({
        actions: {
          track: {
            input: z.object({ name: z.string(), player: z.string() }),
            run: (input) => (log('track', input), 'x...x...'),
          },
        },
        name: 'music',
      }),
    ],
    providers: [openai({ apiKey: 'fixture', baseUrl: \`\${env.CODE_URL}/v1\` })],
  })
  const session = await client.session.create({
    harness: 'codex',
    model: 'custom-gpt',
    system: 'Make music.',
  })
  const results: string[] = []
  session.on('events', (events) => {
    for (const event of events) if (event.type === 'tool.result') results.push(event.payload.result)
  })
  const finished = await session.wait(await session.send({ prompt: 'go' }))
  await client.dispose()
  return Response.json({
    effects,
    message: finished.result?.ok?.message,
    results,
    status: finished.status,
  })
}

export default {
  async fetch(request: Request, env: { CODE_URL: string; REPLAY_URL: string }) {
    if (new URL(request.url).pathname === '/code') return codeModeTurn(env)
    // The server's brain runs the request that a device sent.
    const modules = { inboxModule: inbox, module: engine, remoteModule: remote }
    const brain = Client.create({
      ...modules,
      plugins: [server({ authorize: () => ({ caller: 'ana', namespace: 'viem' }) })],
      providers: [anthropic({ apiKey: 'fixture', baseUrl: env.REPLAY_URL })],
      store: Store.memory(),
    })
    const device = Client.create({
      ...modules,
      providers: [],
      remote: Store.remote({ transport: loopback(brain), url: 'http://brain.local' }),
      store: Store.memory(),
    })
    const session = await device.session.create({ model: 'claude-opus-5-5' })
    const finished = await session.wait(await session.send({ prompt: 'ping' }))
    await device.dispose()
    await brain.dispose()
    return Response.json({ message: finished.result?.ok?.message, status: finished.status })
  },
}
`

try {
  Fs.writeFileSync(
    Path.join(directory, 'package.json'),
    JSON.stringify({ name: 'consumer', private: true, type: 'module' }),
  )
  Fs.writeFileSync(Path.join(directory, 'consumer.ts'), consumer)
  Fs.writeFileSync(
    Path.join(directory, 'tsconfig.json'),
    JSON.stringify({
      compilerOptions: {
        exactOptionalPropertyTypes: true,
        module: 'nodenext',
        noEmit: true,
        noUncheckedIndexedAccess: true,
        strict: true,
        target: 'esnext',
        typeRoots: [Path.join(root, 'node_modules/@types')],
        types: ['node'],
      },
      files: ['consumer.ts'],
    }),
  )

  // Runs asynchronously, so the mock keeps answering the consumer.
  const run = async (
    command: string,
    options: { args: readonly string[]; env?: Record<string, string> | undefined },
  ) => {
    const args = options.args
    const child = ChildProcess.spawn(command, args, {
      cwd: directory,
      env: { ...process.env, ...options.env },
      stdio: 'inherit',
    })
    const [code] = (await once(child, 'exit')) as [number | null]
    if (code !== 0) throw new Error(`${command} ${args.join(' ')} exited with ${code}.`)
  }
  await run(Path.join(root, 'node_modules/.bin/publint'), { args: ['--strict', tarball] })
  await run('npm', { args: ['install', '--no-audit', '--no-fund', tarball] })
  const manifest = JSON.parse(
    Fs.readFileSync(Path.join(directory, 'node_modules/zeptos/package.json'), 'utf8'),
  ) as { exports: Record<string, unknown> }
  const modules = Object.keys(manifest.exports)
    .filter((key) => key.endsWith('.wasm'))
    .map((key) => key.slice(2))
  await run(Path.join(root, 'node_modules/.bin/attw'), {
    args: [
      tarball,
      '--profile',
      'esm-only',
      ...(modules.length > 0 ? ['--exclude-entrypoints', ...modules] : []),
    ],
  })
  await run(Path.join(root, 'node_modules/.bin/tsc'), { args: ['-p', '.'] })
  // Each runtime gets its own mock, since a replay answers its recorded exchange once.
  for (const [command, args] of [
    [process.execPath, ['consumer.ts']],
    ...runtimes
      .filter((name) => name === 'bun' || name === 'deno')
      .map(
        (name) => [name, name === 'deno' ? ['run', '-A', 'consumer.ts'] : ['consumer.ts']] as const,
      ),
  ] as const) {
    const server = await Replay.start({ fixture: 'anthropic/hello.json' })
    await run(command, { args, env: { REPLAY_URL: server.url } })
    await server.close()
  }
  if (runtimes.includes('browser')) {
    const server = await Replay.start({ fixture: 'anthropic/hello.json' })
    const exports = manifest.exports as Record<string, string | { default: string }>
    const file = (key: string) => {
      const entry = exports[key]!
      return `/node_modules/zeptos/${(typeof entry === 'string' ? entry : entry.default).slice(2)}`
    }
    const imports = Object.fromEntries(
      Object.keys(exports)
        .filter((key) => !key.endsWith('.wasm'))
        .map((key) => [key === '.' ? 'zeptos' : `zeptos/${key.slice(2)}`, file(key)]),
    )
    const page = `<!doctype html>
<script type="importmap">${JSON.stringify({ imports })}</script>
<script type="module">
import { Client, Store } from 'zeptos'
import { anthropic } from 'zeptos/providers'
const answer = await (async () => {
  try {
    const module = await WebAssembly.compileStreaming(fetch('${file('./zeptos.wasm')}'))
    const inboxModule = await WebAssembly.compileStreaming(fetch('${file('./zeptos-inbox.wasm')}'))
    const client = Client.create({
      inboxModule,
      module,
      providers: [anthropic({ apiKey: 'fixture', baseUrl: location.origin })],
      store: Store.memory(),
    })
    const session = await client.session.create({ model: 'claude-opus-5-5' })
    const finished = await session.wait(await session.send({ prompt: 'ping' }))
    await client.dispose()
    return { message: finished.result?.ok?.message, status: finished.status }
  } catch (error) {
    return { error: String(error) }
  }
})()
await fetch('/answer', { body: JSON.stringify(answer), method: 'POST' })
</script>`
    let resolve: (answer: string) => void = () => {}
    const answered = new Promise<string>((done) => (resolve = done))
    // The paths the page asked for, printed when it does not answer.
    const served: string[] = []
    // Serves the page and the installed package, takes the answer, and passes the model call to the
    // mock, so the page makes every request to its own origin.
    const site = Http.createServer((request, response) => {
      served.push(request.url ?? '/')
      const chunks: Buffer[] = []
      request.on('data', (chunk: Buffer) => chunks.push(chunk))
      request.on('end', async () => {
        const body = Buffer.concat(chunks)
        const url = request.url ?? '/'
        if (url === '/answer') {
          response.end()
          return resolve(body.toString())
        }
        if (url.startsWith('/v1/')) {
          const upstream = await fetch(`${server.url}${url}`, {
            body,
            headers: Object.fromEntries(
              Object.entries(request.headers).filter(
                (entry): entry is [string, string] =>
                  typeof entry[1] === 'string' && entry[0] !== 'host',
              ),
            ),
            method: request.method ?? 'POST',
          })
          response.writeHead(upstream.status, Object.fromEntries(upstream.headers))
          return response.end(Buffer.from(await upstream.arrayBuffer()))
        }
        if (url === '/') {
          response.writeHead(200, { 'content-type': 'text/html' })
          return response.end(page)
        }
        const path = Path.join(directory, url)
        if (!path.startsWith(directory) || !Fs.existsSync(path)) {
          response.writeHead(404)
          return response.end()
        }
        const type = path.endsWith('.wasm') ? 'application/wasm' : 'text/javascript'
        response.writeHead(200, { 'content-type': type })
        response.end(Fs.readFileSync(path))
      })
    })
    site.listen(0, '127.0.0.1')
    await once(site, 'listening')
    const { port } = site.address() as Net.AddressInfo
    const profile = Fs.mkdtempSync(Path.join(Os.tmpdir(), 'zeptos-chrome-'))
    const chrome = ChildProcess.spawn(
      process.env.CHROME ?? 'google-chrome',
      [
        '--headless=new',
        '--disable-crash-reporter',
        '--no-first-run',
        '--no-sandbox',
        `--user-data-dir=${profile}`,
        `http://127.0.0.1:${port}/`,
      ],
      { detached: true, stdio: ['ignore', 'ignore', 'pipe'] },
    )
    // Chrome's log, printed when the page does not answer.
    let log = ''
    chrome.stderr!.on('data', (chunk: Buffer) => (log = (log + chunk.toString()).slice(-8192)))
    try {
      const timeout = new Promise<never>((_, reject) =>
        setTimeout(() => reject(new Error('The page did not answer within 60 s.')), 60_000).unref(),
      )
      const answer = JSON.parse(
        await Promise.race([answered, timeout]).catch((error: unknown) => {
          console.error(`The page asked for ${JSON.stringify(served)}. Chrome wrote:\n${log}`)
          throw error
        }),
      ) as Record<string, string>
      if (answer.status !== 'completed' || answer.message !== 'Hello from zeptos.')
        throw new Error(`The browser answered ${JSON.stringify(answer)}.`)
      console.log('browser: the packed package ran a request with its engine from compileStreaming')
    } finally {
      process.kill(-chrome.pid!, 'SIGTERM')
      site.close()
      await server.close()
      // Chrome may still write its profile after SIGTERM.
      Fs.rmSync(profile, { force: true, maxRetries: 10, recursive: true, retryDelay: 100 })
    }
  }
  if (runtimes.includes('workerd')) {
    Fs.writeFileSync(Path.join(directory, 'worker.ts'), worker)
    Fs.writeFileSync(
      Path.join(directory, 'wrangler.json'),
      JSON.stringify({ compatibility_date: '2026-11-01', main: 'worker.ts', name: 'consumer' }),
    )
    // The Worker's Code Mode turn imports Zembed's cell module and Zod, which the consumer
    // installs at the tests' versions.
    const version = (name: string) =>
      (
        JSON.parse(
          Fs.readFileSync(Path.join(root, `node_modules/${name}/package.json`), 'utf8'),
        ) as { version: string }
      ).version
    await run('npm', {
      args: [
        'install',
        '--no-audit',
        '--no-fund',
        `zembed@${version('zembed')}`,
        `zod@${version('zod')}`,
      ],
    })
    const server = await Replay.start({ fixture: 'anthropic/hello.json' })
    const coded = await Replay.start({ fixture: 'zeptos/codex-cell-image.json', mode: 'script' })
    const port = await new Promise<number>((resolve) => {
      const probe = Net.createServer().listen(0, '127.0.0.1', () => {
        const { port } = probe.address() as Net.AddressInfo
        probe.close(() => resolve(port))
      })
    })
    // Its own process group, so the stop below reaches wrangler's workerd children.
    const wrangler = ChildProcess.spawn(
      Path.join(root, 'node_modules/.bin/wrangler'),
      [
        'dev',
        '--ip',
        '127.0.0.1',
        '--port',
        String(port),
        '--var',
        `REPLAY_URL:${server.url}`,
        '--var',
        `CODE_URL:${coded.url}`,
      ],
      {
        cwd: directory,
        detached: true,
        env: { ...process.env, WRANGLER_SEND_METRICS: 'false' },
        stdio: 'inherit',
      },
    )
    try {
      const answer = await (async () => {
        const deadline = Date.now() + 60_000
        while (Date.now() < deadline) {
          const response = await fetch(`http://127.0.0.1:${port}/`).catch(() => undefined)
          if (response) return (await response.json()) as { message: string; status: string }
          await new Promise((resolve) => setTimeout(resolve, 250))
        }
        throw new Error('wrangler dev did not answer within 60 s.')
      })()
      if (answer.status !== 'completed' || answer.message !== 'Hello from zeptos.')
        throw new Error(`workerd answered ${JSON.stringify(answer)}.`)
      console.log('workerd: the packed package ran a request with its engine as a module import')
      const code = (await (await fetch(`http://127.0.0.1:${port}/code`)).json()) as {
        effects: string[]
        message: string
        results: string[]
        status: string
      }
      // The cell prints the pattern and its length, which Python wrote and the shell read.
      if (
        code.status !== 'completed' ||
        code.message !== 'Done.' ||
        JSON.stringify(code.effects) !==
          JSON.stringify(['track {"name":"kick","player":"jack"}']) ||
        !code.results.some((result) => result.includes('x...x...8'))
      )
        throw new Error(`workerd answered ${JSON.stringify(code)} for the Code Mode turn.`)
      console.log("workerd: a cell ran an image's globals, files, Python and the shell")
    } finally {
      process.kill(-wrangler.pid!, 'SIGTERM')
      await server.close()
      await coded.close()
    }
  }
} finally {
  await Replay.verify()
  Fs.rmSync(directory, { force: true, recursive: true })
}
