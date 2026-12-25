/**
 * Runs `zeptos serve`, the native store server, for tests of the package's devices against it. Needs
 * `zig build` first, and `ZEPTOS` overrides the path.
 * @module
 */
import * as ChildProcess from 'node:child_process'
import * as Readline from 'node:readline'

/** A running `zeptos serve`. */
export type Server = {
  /** Kills the server with SIGKILL, and resolves once it exited. Safe to call again. */
  kill(): Promise<void>
  /** The port it listens on. */
  port: number
  /** The server's origin. */
  url: string
}

/** The bearer token that every {@link start}ed server takes. */
export const token = 'fixture'

/** Starts a server on `home`, whose brain sends its model calls to `provider`. */
export async function start(options: start.Options): Promise<Server> {
  const { cwd, home, port = 0, provider } = options
  const path = new URL('../../../zig-out/bin/zeptos', import.meta.url).pathname
  const child = ChildProcess.spawn(
    process.env.ZEPTOS ?? path,
    ['serve', '--listen', `127.0.0.1:${port}`, '--home', home, '-C', cwd]
      .concat(['--orchestration', 'direct'])
      .concat(provider ? [] : ['--no-brain']),
    {
      env: {
        ...process.env,
        ZEPTOS_ANTHROPIC_API_KEY: 'fixture',
        ZEPTOS_ANTHROPIC_BASE_URL: provider,
        ZEPTOS_SERVE_TOKEN: token,
      },
      stdio: ['ignore', 'pipe', 'inherit'],
    },
  )
  const exit = new Promise<void>((resolve) => child.once('exit', () => resolve()))
  const first = await Promise.race([
    Readline.createInterface({ input: child.stdout })[Symbol.asyncIterator]().next(),
    exit.then(() => Promise.reject(new Error('zeptos serve exited before it listened.'))),
  ])
  const listening = JSON.parse(first.value as string) as { port: number }
  return {
    async kill() {
      child.kill('SIGKILL')
      await exit
    },
    port: listening.port,
    url: `http://127.0.0.1:${listening.port}`,
  }
}

/** Types of {@link start}. */
export declare namespace start {
  type Options = {
    /** The brain's workspace. */
    cwd: string
    /** Where the server keeps its store. */
    home: string
    /** The port to listen on. @default 0, a free one */
    port?: number | undefined
    /** The model provider's origin. Without one the server runs no session. */
    provider?: string | undefined
  }
}
