/**
 * The HTTP transport: each request sent with `fetch`.
 * @module
 */
import * as Transport from '../Transport.js'

/**
 * Returns a transport that sends each request with `fetch`. `fetch` is told not to follow
 * redirects, and the engine fails a request answered with one, so the provider's credentials never
 * reach another URL.
 *
 * @example
 * ```ts
 * import { anthropic } from 'zeptos/providers'
 * import { http } from 'zeptos/transports'
 *
 * const provider = anthropic({ transport: http({ fetch: gateway.fetch }) })
 * ```
 */
export function http(options: http.Options = {}): Transport.Http {
  return Transport.from({
    request(request) {
      const send = options.fetch ?? globalThis.fetch
      return send(request.url, {
        // `fetch` refuses a GET with a body, even an empty one.
        ...(request.method === 'GET' ? {} : { body: request.body }),
        headers: request.headers,
        method: request.method,
        redirect: 'manual',
        signal: request.signal,
      })
    },
    type: 'http',
  })
}

/** Types of {@link http}. */
export declare namespace http {
  type Options = {
    /** Sends each request, such as through a gateway. @default globalThis.fetch */
    fetch?: ((input: string, init: RequestInit) => Promise<Response>) | undefined
  }
}
