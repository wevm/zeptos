/**
 * Runs each example as a consumer does, in its own Node process, against `zeptos-mock` replaying a
 * recorded exchange, and checks what it prints and how it exits.
 * @module
 */
import * as ChildProcess from 'node:child_process'
import { once } from 'node:events'
import * as Fs from 'node:fs/promises'
import * as Os from 'node:os'
import * as Path from 'node:path'
import * as Readline from 'node:readline'
import * as Pg from 'pg'
import * as Replay from '../../test/Replay.js'

const root = Path.resolve(import.meta.dirname, '../..')
/** The repository of `run-on-hand.ts`, which its model makes and clones, and `dot`. */
const clones = await Fs.mkdtemp(Path.join(Os.tmpdir(), 'zeptos-example-clones-'))
afterAll(() => Fs.rm(clones, { force: true, recursive: true }))
/** A 1x1 PNG of 70 bytes. */
const dot = Path.join(clones, 'dot.png')
await Fs.writeFile(
  dot,
  'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNk+M9QDwADhgGAWjR9awAAAABJRU5ErkJggg==',
  'base64',
)
/** Resolves the package from its source, and sends each vendor's requests to the mock. */
const imports = [
  ['--import', './scripts/internal/resolve.ts'],
  ['--import', './examples/_test/setup.ts'],
].flat()

/** Starts `zeptos hand` on a port, for the example that dials one. */
async function listen() {
  const child = ChildProcess.spawn(
    Path.resolve(root, '../../zig-out/bin/zeptos'),
    ['hand', '--listen', '127.0.0.1:0', '--token', 'fixture', '-C', clones],
    { stdio: ['ignore', 'ignore', 'pipe'] },
  )
  const lines = Readline.createInterface({ input: child.stderr })[Symbol.asyncIterator]()
  const line = (await lines.next()).value as string
  return {
    close: () => child.kill(),
    url: `ws://${/listening on (\S+)/.exec(line)?.[1]}`,
  }
}

/** Runs the server example `file` on a fresh Postgres database, with the mock as its vendor. */
async function serve(file: string, provider: string) {
  const url = process.env.ZEPTOS_POSTGRES_URL
  if (!url)
    throw new Error(
      'Set ZEPTOS_POSTGRES_URL to a Postgres server the suite may create databases on.',
    )
  const name = `zeptos_${crypto.randomUUID().replaceAll('-', '')}`
  const admin = new Pg.Client({ connectionString: url })
  await admin.connect()
  await admin.query(`CREATE DATABASE ${name}`)
  const database = new URL(url)
  database.pathname = `/${name}`

  const child = ChildProcess.spawn(
    process.execPath,
    [...imports, './examples/_test/serve.ts', file],
    {
      cwd: root,
      env: {
        ...process.env,
        ANTHROPIC_API_KEY: '[REDACTED:api-key]',
        BRAIN_TOKEN: 'fixture',
        DATABASE_URL: database.href,
        ZEPTOS_ANTHROPIC_BASE_URL: provider,
      },
      stdio: ['ignore', 'pipe', 'inherit'],
    },
  )
  const exited = once(child, 'exit')
  const close = async () => {
    child.kill('SIGKILL')
    await exited
    await admin.query(`DROP DATABASE ${name} WITH (FORCE)`)
    await admin.end()
  }
  const first = await Readline.createInterface({ input: child.stdout })
    [Symbol.asyncIterator]()
    .next()
  if (first.done) {
    await close()
    throw new Error(`${file} exited before it listened.`)
  }
  const { port } = JSON.parse(first.value) as { port: number }
  return { close, url: `http://127.0.0.1:${port}` }
}

/**
 * Each example, its arguments, the fixture it runs against, the variable that points its provider
 * at the replay server, and what it prints. `examples/*.zig` run the same fixtures in
 * `tools/examples.zig`.
 */
const examples: readonly {
  args?: readonly string[]
  /**
   * A recording in `tests/fixtures/claude-code` that the mock replays as the `claude` program,
   * named by `ZEPTOS_CLAUDE_CODE`.
   */
  claude?: string
  env?: string
  file: string
  fixture: string
  /** The mock also stands in for the Gemini API, at `ZEPTOS_GEMINI_BASE_URL`. */
  gemini?: boolean
  /** The mock also stands in for the login's issuer, at `ZEPTOS_CLAUDE_ISSUER_URL`. */
  issuer?: boolean
  /** A saved Claude login: written as `.zeptos/claude.json` in the example's `HOME`. */
  login?: string
  /** Agent scripts route each request by its body, since sessions interleave. */
  mode?: 'script'
  /** The mock also stands in for OpenAI, at `ZEPTOS_OPENAI_BASE_URL`, after the first provider. */
  openai?: boolean
  /** A `zeptos hand` listens beside the example, at `HAND_URL`. */
  hand?: true
  /**
   * The example that is this one's server, on a fresh Postgres database, at `ZEPTOS_BRAIN_URL`. The
   * mock answers the server's requests.
   */
  serve?: string
  stdout: string
  /** The longest the example may run, in milliseconds, for one that must not wait out a timer. */
  within?: number
  /** The server is `zeptos-sim`, whose queue the example posts a fault to. */
  zeptosSim?: boolean
}[] = [
  {
    file: 'examples/agents.ts',
    fixture: 'zeptos/claude-cell-agents.json',
    mode: 'script',
    stdout:
      'Waiting.\nDone.\nagent 1 (background, depth 1): completed\n' +
      'restored agent 1 (foreground): completed\n',
  },
  {
    file: 'examples/attachments.ts',
    fixture: 'anthropic/hello.json',
    stdout: 'attached image/png 6b7fa434f92a\nHello from zeptos.\n',
  },
  {
    args: ['ping'],
    claude: 'example.jsonl',
    file: 'examples/claude-code.ts',
    fixture: 'anthropic/hello.json',
    stdout: 'Hello from zeptos.\n',
  },
  {
    file: 'examples/background.ts',
    fixture: 'zeptos/bash-background-round.json',
    stdout: 'Bash completed\nBash completed\nDone.\n',
  },
  {
    args: ['ping'],
    file: 'examples/basic.ts',
    fixture: 'anthropic/hello.json',
    stdout: 'Hello from zeptos.\n',
  },
  {
    env: 'ZEPTOS_OPENAI_BASE_URL',
    file: 'examples/code-mode.ts',
    fixture: 'zeptos/codex-cell-tool.json',
    mode: 'script',
    stdout: 'weather Paris\nweather completed\nexec_command completed\nexec completed\nDone.\n',
  },
  {
    env: 'ZEPTOS_OPENAI_BASE_URL',
    file: 'examples/custom-agent.ts',
    fixture: 'zeptos/codex-cell-music.json',
    mode: 'script',
    stdout:
      'set_tempo 124\nset_tempo completed\nexec completed\nDone.\n' +
      'voice: You talk to a player about their song. Delegate every change to the song.\n',
  },
  {
    env: 'ZEPTOS_OPENAI_BASE_URL',
    file: 'examples/music.ts',
    fixture: 'zeptos/codex-cell-actions.json',
    mode: 'script',
    stdout: 'track jack kick\nsidechain jack/kick 0.7\nDone.\n',
  },
  {
    env: 'ZEPTOS_OPENAI_BASE_URL',
    file: 'examples/image.ts',
    fixture: 'zeptos/codex-cell-image.json',
    mode: 'script',
    stdout: 'track jack kick\nDone.\n',
  },
  {
    env: 'ZEPTOS_OPENAI_BASE_URL',
    file: 'examples/sandbox-files.ts',
    fixture: 'zeptos/codex-cell-files.json',
    mode: 'script',
    stdout: 'exec completed\nDone.\n',
  },
  {
    env: 'ZEPTOS_OPENAI_BASE_URL',
    file: 'examples/sandbox.ts',
    fixture: 'zeptos/codex-cell-sandbox.json',
    stdout: 'sh.command completed\nexec completed\nDone.\n',
  },
  {
    file: 'examples/compact.ts',
    fixture: 'anthropic/compact.json',
    stdout: 'while running: busy\nHello from zeptos.\nafter: compacted\n',
  },
  {
    file: 'examples/effort.ts',
    fixture: 'anthropic/hello.json',
    stdout: 'Hello from zeptos.\n',
  },
  {
    file: 'examples/rules.ts',
    fixture: 'anthropic/hello.json',
    stdout: 'Hello from zeptos.\n',
  },
  {
    file: 'examples/channels.ts',
    fixture: 'anthropic/hello.json',
    serve: 'examples/shared-server.ts',
    stdout: 'ana is typing\n',
  },
  {
    args: [':memory:'],
    file: 'examples/shared.ts',
    fixture: 'anthropic/hello.json',
    serve: 'examples/shared-server.ts',
    stdout: 'pending: ping\nana: ping\nHello from zeptos.\n',
    // The server reads its first input at once, though its process is younger than the 5 s between
    // two reads of the store.
    within: 4_000,
  },
  {
    args: [dot],
    file: 'examples/shared-files.ts',
    fixture: 'anthropic/hello.json',
    serve: 'examples/shared-server.ts',
    stdout: '70 bytes\nHello from zeptos.\n',
  },
  {
    file: 'examples/mount.ts',
    fixture: 'anthropic/hello.json',
    stdout: 'ana: ping\nHello from zeptos.\n{"turns":1}\n',
  },
  {
    file: 'examples/shared-agents.ts',
    fixture: 'zeptos/agents-host-message.json',
    mode: 'script',
    stdout: 'claude-sonnet-5-5: Waiting.\nagent 1: Said bye.\n',
  },
  {
    file: 'examples/stop.ts',
    fixture: 'zeptos/interrupted-claude.json',
    stdout: 'first: cancelled\nsecond: Hello from zeptos.\n',
  },
  {
    // Nothing listens on port 9, so the device stays offline.
    args: ['http://127.0.0.1:9'],
    file: 'examples/take-back.ts',
    fixture: 'anthropic/hello.json',
    stdout: 'pending, 1 unsent\ncancelled, 0 unsent\n',
  },
  {
    file: 'examples/structured-output.ts',
    fixture: 'anthropic/structured-output.json',
    stdout: '{"city":"Paris","population":2100000}\n',
  },
  {
    file: 'examples/drives.ts',
    fixture: 'zeptos/cell-agents-drives-bound.json',
    mode: 'script',
    stdout: 'Waiting.\nGot A.\nSerial.\n',
  },
  {
    env: 'ZEPTOS_OPENAI_BASE_URL',
    file: 'examples/hand.ts',
    fixture: 'zeptos/codex-cell-tool.json',
    mode: 'script',
    stdout: 'weather Paris\nweather completed\nexec_command completed\nexec completed\nDone.\n',
  },
  {
    file: 'examples/hand-agents.ts',
    fixture: 'zeptos/cell-agents-drives-bound.json',
    mode: 'script',
    stdout: 'agent 1: 1\nagent 2: 1\nroot: 0\n',
  },
  {
    env: 'ZEPTOS_OPENAI_BASE_URL',
    file: 'examples/hand-connect.ts',
    fixture: 'zeptos/codex-exec-echo.json',
    stdout: 'exec_command completed\nDone.\n',
    within: 15_000,
  },
  {
    env: 'ZEPTOS_OPENAI_BASE_URL',
    file: 'examples/hand-listen.ts',
    fixture: 'zeptos/codex-exec-echo.json',
    stdout: 'exec_command completed\nDone.\n',
    // The hand's connection drops when the server closes after the session, and is not dialed
    // again for the 30 s a live session would.
    within: 15_000,
  },
  {
    env: 'ZEPTOS_OPENAI_BASE_URL',
    file: 'examples/hand-url.ts',
    fixture: 'zeptos/codex-exec-echo.json',
    hand: true,
    stdout: 'exec_command completed\nDone.\n',
  },
  {
    env: 'ZEPTOS_OPENAI_BASE_URL',
    file: 'examples/hand-switch.ts',
    fixture: 'zeptos/hand-turns.json',
    stdout: 'cloud:\nvisit\nvisit\nlocal:\nvisit\n',
  },
  {
    args: ['Run the tests', clones, `zeptos hand --stdio -C ${clones}/cloud`],
    env: 'ZEPTOS_OPENAI_BASE_URL',
    file: 'examples/run-on-hand.ts',
    fixture: 'zeptos/hand-offload-example.json',
    stdout: 'exec_command completed\nrun_on_hand completed\nAll 120 tests pass.\n',
  },
  {
    env: 'ZEPTOS_SIM_URL',
    file: 'examples/local.ts',
    fixture: 'anthropic/hello.json',
    stdout: 'http_rate_limit: attempt 2 of 10\nHello from zeptos.\n',
    zeptosSim: true,
  },
  {
    file: 'examples/inbox.ts',
    fixture: 'anthropic/hello.json',
    stdout: 'unowned\nHello from zeptos.\n',
  },
  {
    file: 'examples/messages.ts',
    fixture: 'zeptos/messages.json',
    mode: 'script',
    stdout:
      'Hello from zeptos.\nfirst request: agent-task\nagent 1: Private goodbye.\n' +
      'denied: no request\nreceiver: Notice received.\n',
  },
  {
    args: ['Echo hi', 'zeptos-mock', 'mcp', '../../tests/fixtures/mcp/everything-stdio.json'],
    file: 'examples/mcp.ts',
    fixture: 'zeptos/mcp-echo.json',
    stdout: 'mcp__everything__echo: [{"type":"text","text":"Echo: hi"}]\nDone.\n',
  },
  {
    file: 'examples/labels.ts',
    fixture: 'zeptos/cell-agents-labels.json',
    mode: 'script',
    stdout: 'agent 1: helper\nagent 2: no label\n',
  },
  {
    file: 'examples/lead-providers.ts',
    fixture: 'zeptos/lead-providers.json',
    mode: 'script',
    openai: true,
    stdout: 'GPT says hello.\nagent 1: gpt-6.1-sol from openai on codex\n',
  },
  {
    file: 'examples/mixed-agents.ts',
    fixture: 'zeptos/mixed-agents.json',
    mode: 'script',
    openai: true,
    stdout: 'The GPT agent says hello.\nagent 1: gpt-6.1-sol from openai on codex\n',
  },
  {
    file: 'examples/parallel.ts',
    fixture: 'zeptos/bash-parallel.json',
    stdout: 'one\ntwo\nDone.\ntogether: true\n',
  },
  { file: 'examples/ping.ts', fixture: 'anthropic/hello.json', stdout: 'Hello from zeptos.\n' },
  {
    file: 'examples/plugin.ts',
    fixture: 'anthropic/hello.json',
    stdout: 'Session main, 1 open\nHello from zeptos.\n',
  },
  {
    // The Postgres server the Store suite uses. Without one the example fails to connect.
    args: [process.env.ZEPTOS_POSTGRES_URL ?? 'postgres://unset'],
    file: 'examples/postgres.ts',
    fixture: 'anthropic/two-turns.json',
    stdout: 'Hello from zeptos.\nHello again.\n',
  },
  {
    args: ['anthropic', 'claude-opus-5-5', 'ping'],
    file: 'examples/providers.ts',
    fixture: 'anthropic/hello.json',
    stdout: 'Hello from zeptos.\n',
  },
  {
    args: ['plain', 'claude-opus-5-5', 'ping'],
    file: 'examples/providers.ts',
    fixture: 'anthropic/hello.json',
    stdout: 'Hello from zeptos.\n',
  },
  {
    args: ['gateway', 'claude-opus-5-5', 'ping'],
    env: 'ZEPTOS_GATEWAY_BASE_URL',
    file: 'examples/providers.ts',
    fixture: 'anthropic/hello.json',
    stdout: 'Hello from zeptos.\n',
  },
  {
    args: ['openai', 'gpt-6.1-sol', 'ping'],
    env: 'ZEPTOS_OPENAI_BASE_URL',
    file: 'examples/providers.ts',
    fixture: 'zeptos/codex-ping.json',
    stdout: 'pong\n',
  },
  {
    args: ['openai', 'custom-gpt', 'ping'],
    env: 'ZEPTOS_OPENAI_BASE_URL',
    file: 'examples/providers.ts',
    fixture: 'zeptos/codex-ping.json',
    stdout: 'pong\n',
  },
  {
    args: ['compatible', 'custom-model', 'ping'],
    env: 'ZEPTOS_COMPATIBLE_BASE_URL',
    file: 'examples/providers.ts',
    fixture: 'zeptos/generic-ping.json',
    stdout: 'pong\n',
  },
  {
    args: ['ollama', 'qwen2.5:0.5b', 'ping'],
    env: 'ZEPTOS_OLLAMA_BASE_URL',
    file: 'examples/providers.ts',
    fixture: 'ollama/ping.json',
    stdout: 'pong\n',
  },
  {
    args: ['xai', 'grok-4.7', 'ping'],
    env: 'ZEPTOS_XAI_BASE_URL',
    file: 'examples/providers.ts',
    fixture: 'zeptos/grok-ping.json',
    stdout: 'pong\n',
  },
  {
    args: ['google', 'gemini-3.8-flash', 'ping'],
    env: 'ZEPTOS_GEMINI_BASE_URL',
    file: 'examples/providers.ts',
    fixture: 'zeptos/gemini-ping.json',
    stdout: 'pong\n',
  },
  {
    args: ['follow'],
    file: 'examples/queue.ts',
    fixture: 'zeptos/claude-cell-queue-follow.json',
    stdout: 'second: queued\nfirst: First done.\nsecond: Second done.\n',
  },
  {
    args: ['steer'],
    file: 'examples/queue.ts',
    fixture: 'zeptos/claude-cell-queue-steer.json',
    stdout: 'second: queued\nfirst: Done.\nsecond: cancelled, steered\n',
  },
  {
    file: 'examples/plan.ts',
    fixture: 'anthropic/hello.json',
    issuer: true,
    // Past its deadline, so `Login` refreshes it at the issuer before the request.
    login:
      '{"version":1,"access_token":"access-1","refresh_token":"refresh-1",' +
      '"expires_at_ms":0,"account_id":null}',
    stdout: 'Hello from zeptos.\n',
  },
  {
    file: 'examples/relatives.ts',
    fixture: 'zeptos/cell-agents-relative.json',
    mode: 'script',
    stdout:
      'Waiting.\nHeard.\nagent 0 to agent 2: up 2 down 0\nagent 1 to agent 2: up 1 down ' +
      '0\nagent 2 to agent 2: up 0 down 0\n',
  },
  {
    file: 'examples/resume.ts',
    fixture: 'zeptos/crash-sleep.json',
    stdout:
      'stopped during job\nBash failed: The host crashed while this tool call ran, so its ' +
      'outcome is unknown. Check what it did before you run it again.\njob completed: ' +
      'Done.\n',
  },
  {
    // 24 tokens in at $4 for a million, and 6 out at $20.
    file: 'examples/cost.ts',
    fixture: 'anthropic/hello.json',
    stdout: 'Hello from zeptos.\n$0.000216\n',
  },
  {
    file: 'examples/retries.ts',
    fixture: 'anthropic/server-error.json',
    stdout: 'http_server: attempt 2 of 11 in 585 ms\nHello from zeptos.\n',
  },
  {
    args: [':memory:'],
    file: 'examples/sqlite.ts',
    fixture: 'anthropic/two-turns.json',
    stdout: 'Hello from zeptos.\nlogged: 6\nHello again.\n',
  },
  {
    file: 'examples/event-times.ts',
    fixture: 'anthropic/hello.json',
    stdout: 'answered in under 1 s\n',
  },
  {
    file: 'examples/stream.ts',
    fixture: 'anthropic/tool.json',
    stdout: 'input: {"city": \ninput: "Paris"}\ntext: It is sunny in Paris.\nlogged: 6\n',
  },
  {
    file: 'examples/trajectory.ts',
    fixture: 'zeptos/bash-parallel.json',
    // The same document examples/trajectory.zig prints.
    stdout:
      '{"schema_version":"ATIF-v1.8","session_id":"main","agent":{"name":"zeptos",' +
      '"version":"1.0.0","model_name":"claude-opus-5-5"},"steps":[{"step_id":1,' +
      '"source":"user","message":"Run both checks"},{"step_id":2,"source":"agent",' +
      '"model_name":"claude-opus-5-5","message":"",' +
      '"tool_calls":[{"tool_call_id":"toolu_01One","function_name":"Bash",' +
      '"arguments":{"command":"sleep 0.5; echo one","description":"Sleep one"}},' +
      '{"tool_call_id":"toolu_02Two","function_name":"Bash",' +
      '"arguments":{"command":"sleep 0.5; echo two","description":"Sleep two"}}],' +
      '"observation":{"results":[{"source_call_id":"toolu_01One","content":"one",' +
      '"extra":{"status":"completed"}},{"source_call_id":"toolu_02Two","content":"two",' +
      '"extra":{"status":"completed"}}]}},{"step_id":3,"source":"agent",' +
      '"model_name":"claude-opus-5-5","message":"Done."}],' +
      '"final_metrics":{"total_prompt_tokens":60,"total_completion_tokens":43,' +
      '"total_steps":3}}\n',
  },
  {
    file: 'examples/switch.ts',
    fixture: 'zeptos/claude-cell-queue-follow.json',
    stdout: 'first: claude-opus-5-5: First done.\nsecond: claude-sonnet-5-5: Second done.\n',
  },
  {
    file: 'examples/hooks.ts',
    fixture: 'anthropic/tool.json',
    // The same lines examples/hooks.zig prints.
    stdout:
      'tool.call: weather {"city":"Paris"}\n' +
      'weather: Sunny, 21 °C, checked by a hook\nIt is sunny in Paris.\n',
  },
  {
    file: 'examples/tools.ts',
    fixture: 'anthropic/tool.json',
    stdout: 'weather: Sunny, 21 °C\nIt is sunny in Paris.\n',
  },
  {
    args: ['ping'],
    file: 'examples/transport.ts',
    fixture: 'anthropic/hello.json',
    stdout: 'transport: POST /v1/messages\nHello from zeptos.\n',
  },
  {
    args: ['groq', 'openai/gpt-oss-120b', 'ping'],
    env: 'ZEPTOS_GROQ_BASE_URL',
    file: 'examples/vendors.ts',
    fixture: 'zeptos/generic-ping.json',
    stdout: 'pong\n',
  },
  {
    args: ['acme', 'acme-large', 'ping'],
    env: 'ZEPTOS_ACME_BASE_URL',
    file: 'examples/vendors.ts',
    fixture: 'zeptos/generic-ping.json',
    stdout: 'pong\n',
  },
  {
    file: 'examples/voice.ts',
    fixture: 'zeptos/voice-hello.json',
    openai: true,
    stdout: 'delegated: ping\nspoken under item_1: Hello from zeptos.\nended: close_requested\n',
  },
  {
    file: 'examples/voice-gemini.ts',
    fixture: 'zeptos/voice-gemini.json',
    gemini: true,
    // The same lines examples/voice_gemini.zig prints.
    stdout:
      'token: auth_tokens/fixture\ndelegated: ping\nspoken under call_1: Hello from zeptos.\n' +
      'ended: client_closed\n',
  },
  {
    file: 'examples/yield.ts',
    fixture: 'zeptos/cell-bash-slow.json',
    stdout: 'yielded with job running\njob completed: Done.\n',
  },
]

describe('examples', () => {
  test.each(examples)('$file $args', async (example) => {
    const server = await Replay.start({
      fixture: example.fixture,
      issuer: example.issuer,
      mode: example.mode,
      zeptosSim: example.zeptosSim,
    })
    const home = example.login
      ? await Fs.mkdtemp(Path.join(Os.tmpdir(), 'zeptos-example-home-'))
      : undefined
    if (home && example.login) {
      await Fs.mkdir(Path.join(home, '.zeptos'))
      await Fs.writeFile(Path.join(home, '.zeptos', 'claude.json'), example.login)
    }
    const brain = example.serve ? await serve(example.serve, server.url) : undefined
    const listening = example.hand ? await listen() : undefined
    const started = Date.now()
    const child = ChildProcess.spawn(
      process.execPath,
      [...imports, example.file, ...(example.args ?? [])],
      {
        // Workspace examples run in the package root, as `pnpm example` does.
        cwd: root,
        env: {
          ...process.env,
          ANTHROPIC_API_KEY: 'sk-test',
          GEMINI_API_KEY: 'sk-example',
          OPENAI_API_KEY: 'sk-example',
          // Seed 0 pins each retry's jitter, so a printed wait holds.
          ZEPTOS_RETRY_SEED: '0',
          // The hand example starts `zeptos hand --stdio`, from the build of this checkout.
          PATH: `${Path.resolve(root, '../../zig-out/bin')}:${process.env.PATH}`,
          [example.env ?? 'ZEPTOS_ANTHROPIC_BASE_URL']: server.url,
          ...(example.issuer ? { ZEPTOS_CLAUDE_ISSUER_URL: server.url } : {}),
          ...(example.openai ? { ZEPTOS_OPENAI_BASE_URL: server.url } : {}),
          ...(example.gemini
            ? { GEMINI_API_KEY: 'gemini-example', ZEPTOS_GEMINI_BASE_URL: server.url }
            : {}),
          ...(home ? { HOME: home } : {}),
          ...(listening
            ? { HAND_TOKEN: 'fixture', HAND_URL: listening.url, SANDBOX_TOKEN: 'org' }
            : {}),
          ...(brain ? { BRAIN_TOKEN: 'fixture', ZEPTOS_BRAIN_URL: brain.url } : {}),
          ...(example.claude
            ? {
                ZEPTOS_CLAUDE_CODE: Path.resolve(root, '../../zig-out/bin/zeptos-mock'),
                ZEPTOS_MOCK_CLAUDE: Path.resolve(
                  root,
                  '../../tests/fixtures/claude-code',
                  example.claude,
                ),
              }
            : {}),
        },
        stdio: ['ignore', 'pipe', 'pipe'],
      },
    )
    let stdout = ''
    let stderr = ''
    child.stdout.on('data', (chunk: Buffer) => (stdout += chunk))
    child.stderr.on('data', (chunk: Buffer) => (stderr += chunk))

    const [code] = (await once(child, 'exit')) as [number | null]
    const late = example.within !== undefined && Date.now() - started > example.within
    await brain?.close()
    listening?.close()
    if (home) await Fs.rm(home, { force: true, recursive: true })

    expect({ code, late, stderr, stdout }).toStrictEqual({
      code: 0,
      late: false,
      stderr: '',
      stdout: example.stdout,
    })
  })
})
