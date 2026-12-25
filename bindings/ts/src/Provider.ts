/**
 * Providers: the model vendors a session sends model requests to. The engine writes each request
 * and names its path. The provider adds its base URL and credentials, so the engine never holds a
 * token, and its transport sends the request. A provider's limiter holds the requests of every
 * session on it after a throttled answer.
 * @module
 */
import type * as Transport from './Transport.js'

/** A model vendor. */
export type Provider<id extends string = string> = {
  /** The API origin that the engine's request paths, such as `/v1/messages`, are appended to. */
  readonly baseUrl: string
  /** Returns the credentials to add to one request. */
  headers?: ((request: Transport.Request) => HeadersInit | Promise<HeadersInit>) | undefined
  /** Names the provider when a client has several. */
  readonly id: id
  /**
   * Holds the provider's requests after a throttled answer, shared by every session on it. A
   * host may pass one that processes share, such as one backed by a database.
   * @default a {@link limiter} for each client
   */
  readonly limiter?: Limiter | undefined
  /**
   * Whether a subscription plan authorizes the requests instead of an API key, so the engine
   * shapes Claude requests as Claude Code's, as native `zeptos` does on a saved login. @default false
   */
  readonly plan?: boolean | undefined
  /** Sends the provider's requests. */
  readonly transport: Transport.Transport
}

/**
 * Returns a {@link Provider} from a custom implementation.
 *
 * @example
 * ```ts
 * import { Provider } from 'zeptos'
 * import { http } from 'zeptos/transports'
 *
 * const gateway = Provider.from({
 *   baseUrl: 'https://gateway.example',
 *   headers: () => ({ authorization: `Bearer ${process.env.GATEWAY_TOKEN}` }),
 *   id: 'gateway',
 *   transport: http(),
 * })
 * ```
 */
export function from<const provider extends Provider>(provider: provider): provider {
  return provider
}

/**
 * Holds requests after a throttled answer. A 429 or 529 with a Retry-After calls `hold`, and each
 * request first awaits `ready`.
 */
export type Limiter = {
  /** Holds later requests for `ms` milliseconds from now, unless an earlier hold lasts longer. */
  hold(ms: number): void
  /** Settles once the hold passed, or once `signal` aborts. */
  ready(signal: AbortSignal): Promise<void>
}

/**
 * Returns a {@link Limiter} in memory. It holds a request until the latest hold passed, plus a
 * random share of up to a quarter of the wait, so the sessions it holds do not resume together.
 * A hold lasts at most 60 s, the longest wait a model call takes for a plain retry.
 *
 * @example
 * ```ts
 * import { Client, Provider } from 'zeptos'
 * import { anthropic } from 'zeptos/providers'
 *
 * // Two clients whose sessions hold back together after a 429.
 * const limiter = Provider.limiter()
 * const a = Client.create({ providers: [{ ...anthropic(), limiter }] })
 * const b = Client.create({ providers: [{ ...anthropic(), limiter }] })
 * ```
 */
export function limiter(): Limiter {
  let until = 0
  return {
    hold(ms) {
      until = Math.max(until, performance.now() + Math.min(ms, 60_000))
    },
    async ready(signal) {
      const left = until - performance.now()
      if (left <= 0 || signal.aborted) return
      const share = crypto.getRandomValues(new Uint16Array(1))[0]! / 65_536
      await new Promise<void>((resolve) => {
        const timer = setTimeout(done, left + (left / 4) * share)
        function done() {
          clearTimeout(timer)
          signal.removeEventListener('abort', done)
          resolve()
        }
        signal.addEventListener('abort', done, { once: true })
      })
    },
  }
}
