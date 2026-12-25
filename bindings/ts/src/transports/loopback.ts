/**
 * The loopback transport: requests answered by a server client in the same process.
 * @module
 */
import * as Transport from '../Transport.js'

/**
 * Returns a transport that sends each request straight to `client.server.fetch`, for a test or an
 * app that hosts its own server. The request takes the whole HTTP path without a socket.
 *
 * @example
 * ```ts
 * import { Store } from 'zeptos'
 * import { loopback } from 'zeptos/transports'
 *
 * const remote = Store.remote({ transport: loopback(serverClient), url: 'http://brain.local' })
 * ```
 */
export function loopback(client: loopback.Client): Transport.Http {
  return Transport.from({
    request(request) {
      return client.server.fetch(
        new Request(request.url, {
          ...(request.method === 'GET' ? {} : { body: request.body }),
          headers: request.headers,
          method: request.method,
          signal: request.signal,
        }),
      )
    },
    type: 'http',
  })
}

/** Types of {@link loopback}. */
export declare namespace loopback {
  /** A client with the `server()` plugin. */
  type Client = { server: { fetch(request: Request): Promise<Response> } }
}
