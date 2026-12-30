/**
 * Replays recorded provider exchanges for the suites: starts `zeptos-mock` on a fixture of
 * `tests/fixtures`, which checks each request against the provider contract, or `zeptos-sim`, the same
 * mock with its queue at `/zeptos-sim/queue`.
 * Replay is strict: {@link verify} closes the servers a test started and fails the test when one
 * refused a request. Needs `zig build` first, and `ZEPTOS_MOCK` and `ZEPTOS_SIM` override the paths.
 * @module
 */
import * as ChildProcess from 'node:child_process'
import * as Fs from 'node:fs/promises'
import * as Readline from 'node:readline'

const root = new URL('../../../', import.meta.url)

/** One case of `tests/replay/cases.json`, which `zig build replay` runs on the native engine. */
export type Case = {
  /** The `tests/fixtures` file that `zeptos-mock` replays. */
  fixture: string
  /** The outcome of each turn, in order. */
  turns: readonly { error?: string; status: string; text?: string }[]
}

/** A running `zeptos-mock`. */
export type Server = {
  /** Closes the mock's stdin, which ends it, and resolves once it exited. Safe to call again. */
  close(): Promise<void>
  /** The origin a provider's `baseUrl` points at. */
  url: string
}

/** The servers started since the last {@link verify}, with the requests each refused. */
const started = new Map<Server, readonly string[]>()

/** The replay cases. */
export const cases = JSON.parse(
  await Fs.readFile(new URL('tests/replay/cases.json', root), 'utf8'),
) as readonly Case[]

/** Name only the child session in a spawn result, even inside nested JSON strings. */
export function spawnSessions(text: string): string {
  return text.replace(
    /(\{(\\*")agent_id\2:[0-9]+,\2session_id\2:\2)[0-9a-f]{32}(?=\2,\2mode\2:)/g,
    '$1<hex>',
  )
}

/** Starts `zeptos-mock` replaying `fixture`, and resolves once it prints its port. */
export async function start(options: start.Options): Promise<Server> {
  const fixture = new URL(options.fixture, new URL('tests/fixtures/', root)).pathname
  const record = options.record ? ['--record', options.record] : []
  const issuer = options.issuer ? ['--issuer'] : []
  const child = ChildProcess.spawn(
    options.zeptosSim
      ? (process.env.ZEPTOS_SIM ?? new URL('zig-out/bin/zeptos-sim', root).pathname)
      : (process.env.ZEPTOS_MOCK ?? new URL('zig-out/bin/zeptos-mock', root).pathname),
    [options.mode ?? 'replay', fixture, ...record, ...issuer],
    { stdio: ['pipe', 'pipe', 'pipe'] },
  )

  const refused: string[] = []
  // The mock logs each request it refused, for a contract rule or a mismatch, as `request <n>:`.
  Readline.createInterface({ input: child.stderr }).on('line', (line) => {
    if (/^(zeptos-mock|zeptos-sim): request \d+: /.test(line)) refused.push(line)
  })

  const exit = new Promise<number | null>((resolve) => child.once('exit', resolve))
  const first = await Promise.race([
    Readline.createInterface({ input: child.stdout })[Symbol.asyncIterator]().next(),
    exit.then((code) => Promise.reject(new Error(`zeptos-mock exited with ${code}.`))),
  ])
  const { port } = JSON.parse(first.value as string) as { port: number }

  const server: Server = {
    async close() {
      child.stdin.end()
      await exit
    },
    url: `http://127.0.0.1:${port}`,
  }
  started.set(server, refused)
  return server
}

/** Types of {@link start}. */
export declare namespace start {
  type Options = {
    /** The fixture under `tests/fixtures`, such as `anthropic/hello.json`, or an absolute path. */
    fixture: string
    /**
     * Whether the mock also stands in for a subscription login's OAuth issuer, which rotates both
     * tokens on every redemption and takes only the newest access token.
     */
    issuer?: boolean | undefined
    /**
     * `replay` answers requests in recorded order, and `script` answers each with the first
     * unused exchange that routes its body, for sessions whose requests interleave. `mcp` serves a
     * fixture of `tests/fixtures/mcp` recorded over HTTP at `/mcp`, as an MCP server.
     * @default 'replay'
     */
    mode?: 'mcp' | 'replay' | 'script' | undefined
    /** A directory where the mock writes each request it received, as `req-<n>.json`. */
    record?: string | undefined
    /** Whether the server is `zeptos-sim`, which also queues exchanges posted to `/zeptos-sim/queue`. */
    zeptosSim?: boolean | undefined
  }
}

/**
 * `text` with the UTC date of now and of ten minutes ago read as `<date>`. A session tells the
 * model today's date, so two runs of it on either side of midnight name different ones. Any other
 * date stays, so a comparison still finds a wrong one. `tests/midnight.zig` does the same.
 */
export function undated(text: string): string {
  const now = Date.now()
  return [now - 600_000, now].reduce(
    (value, at) => value.replaceAll(new Date(at).toISOString().slice(0, 10), '<date>'),
    text,
  )
}

/** Closes every server started since the last call. Throws when one refused a request. */
export async function verify(): Promise<void> {
  const servers = [...started]
  started.clear()
  await Promise.all(servers.map((entry) => entry[0].close()))

  const refused = servers.flatMap((entry) => entry[1])
  if (refused.length > 0) throw new Error(`zeptos-mock refused requests:\n${refused.join('\n')}`)
}

/** Returns the `index`th request the mock recorded in `record`: its body, parsed, and headers. */
export async function request(record: string, index: number): Promise<request.ReturnType> {
  const entry = JSON.parse(await Fs.readFile(`${record}/req-${index}.json`, 'utf8')) as {
    body: string
    headers: Record<string, string>
  }
  return { body: JSON.parse(entry.body), headers: entry.headers }
}

/** Types of {@link request}. */
export declare namespace request {
  type ReturnType = {
    body: unknown
    /** The request's headers, with credentials redacted. */
    headers: Readonly<Record<string, string>>
  }
}
